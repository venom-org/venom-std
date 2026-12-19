//! apps: the installed applications, listed from the `applications/`
//! directories of the XDG data dirs, and a lookup from a program name to the
//! entry that starts it.
//!
//! `scan` walks each directory in order and builds the desktop file ID of
//! every `*.desktop` file: its path under the directory with the separators
//! turned into `-` (`kde/open.desktop` is `kde-open.desktop`). The first
//! directory that has a readable, valid file for an ID wins, so a user copy
//! shadows a system one, and a user copy with `Hidden=true` or `NoDisplay=true`
//! hides the application. Filters are applied after shadowing.
//!
//! Desktop files are untrusted input, so the walk is bounded (`Limits`), a
//! file that is unreadable, not a regular file, too large or malformed is
//! skipped and counted, never fatal, and nothing is ever executed: `TryExec`
//! is resolved on the caller's `PATH` with a stat only. Symbolic links to files
//! are followed; symbolic links to directories are not entered, so a link
//! loop cannot be walked.
//!
//! Strings in an entry (`Name`, `Comment`, ...) are exactly as the file holds
//! them. They may contain terminal control characters: a consumer that draws
//! them in a terminal must strip those first (see `App.name`).
//!
//! `scan` only reads the directories it is given. To also read the data
//! directories of package managers outside the XDG ones, add
//! `prefixes.dirs(..., "applications", ...)` after the XDG directories (a prefix that is already one of them, as
//! `<prefix>/share` or `<prefix>/share/applications`, is not added again).
//!
//! `match` is the lookup from a process name, such as a pane's foreground
//! program, to an entry. It does not look at `PATH`, `env` wrappers or
//! arguments.

const std = @import("std");
const entry = @import("entry.zig");
const exec = @import("exec.zig");
const prefixes = @import("prefixes.zig");
const root_mod = @import("root.zig");
const sys = @import("sys");

pub const Limits = struct {
    /// Desktop files read over the whole scan.
    max_files: usize = 8192,
    /// Directories entered over the whole scan, the roots included.
    max_dirs: usize = 1024,
    /// Subdirectory levels under a root. A deeper subtree is skipped (counted
    /// in `Listing.skipped`) and the rest of the scan goes on.
    max_depth: usize = 8,
    /// Largest desktop file read; a bigger one is skipped.
    max_file_bytes: usize = 256 << 10,
    /// Longest desktop file ID kept.
    max_id: usize = 255,
};

pub const Filter = struct {
    /// Keep an entry with `Hidden=true`.
    hidden: bool = false,
    /// Keep an entry with `NoDisplay=true`.
    no_display: bool = false,
    /// The current desktops, e.g. from `$XDG_CURRENT_DESKTOP`. When set,
    /// `OnlyShowIn` and `NotShowIn` are applied against it; null skips both.
    desktops: ?[]const []const u8 = null,
    /// A `PATH` value (colon separated). When set, an entry whose `TryExec`
    /// does not resolve to an executable file in it is dropped; null skips
    /// the check.
    path: ?[]const u8 = null,
    /// Keep only entries with `Terminal=true`.
    terminal_only: bool = false,
};

pub const Options = struct {
    limits: Limits = .{},
    filter: Filter = .{},
    entry: entry.Options = .{},
};

pub const App = struct {
    /// The desktop file ID, e.g. `org.example.Editor.desktop`.
    id: []const u8,
    entry: entry.DesktopEntry,
    /// Index into the `dirs` passed to `scan` of the directory it came from.
    dir_index: usize,
    /// The basename of the first `Exec` argument, if `Exec` parses.
    program: ?[]const u8,

    /// The localized `Name`, exactly as the file holds it. It is untrusted
    /// text and may hold terminal control characters: strip them before
    /// drawing it in a terminal.
    pub fn name(self: App) []const u8 {
        return self.entry.name;
    }

    /// The localized `Comment`, with the same warning as `name`.
    pub fn comment(self: App) ?[]const u8 {
        return self.entry.comment;
    }
};

pub const Listing = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// Sorted by ID.
    apps: []App,
    /// Files and directories that could not be used: unreadable, too large,
    /// not a regular file, malformed, or a directory link.
    skipped: usize,
    /// A limit stopped the scan early, so the listing may be incomplete.
    truncated: bool,

    pub fn deinit(self: *Listing) void {
        for (self.apps) |*a| a.entry.deinit();
        self.gpa.free(self.apps);
        self.arena.deinit();
    }

    pub fn find(self: Listing, id: []const u8) ?*const App {
        for (self.apps) |*a| if (std.mem.eql(u8, a.id, id)) return a;
        return null;
    }
};

/// Lists the applications under `dirs` (each one an `applications/`
/// directory, first wins). A directory that cannot be opened is skipped.
pub fn scan(
    gpa: std.mem.Allocator,
    io: std.Io,
    dirs: []const []const u8,
    options: Options,
) std.mem.Allocator.Error!Listing {
    var s: Scanner = .{
        .gpa = gpa,
        .io = io,
        .options = options,
        .arena = .init(gpa),
    };
    defer s.seen.deinit(gpa);
    defer s.id.deinit(gpa);
    errdefer {
        for (s.apps.items) |*a| a.entry.deinit();
        s.apps.deinit(gpa);
        s.arena.deinit();
    }

    for (dirs, 0..) |root, index| {
        if (s.truncated) break;
        s.dir_index = index;
        if (s.dirs_seen >= options.limits.max_dirs) {
            s.truncated = true;
            break;
        }
        s.dirs_seen += 1;
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch {
            s.skipped += 1;
            continue;
        };
        defer dir.close(io);
        try s.walk(dir, 0);
    }

    std.mem.sort(App, s.apps.items, {}, lessThan);
    const apps = try s.apps.toOwnedSlice(gpa);
    return .{
        .gpa = gpa,
        .arena = s.arena,
        .apps = apps,
        .skipped = s.skipped,
        .truncated = s.truncated,
    };
}

fn lessThan(_: void, a: App, b: App) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

const Scanner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    arena: std.heap.ArenaAllocator,
    apps: std.ArrayList(App) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// The ID prefix of the directory being walked, then the file's ID.
    id: std.ArrayList(u8) = .empty,
    dir_index: usize = 0,
    files_read: usize = 0,
    dirs_seen: usize = 0,
    skipped: usize = 0,
    truncated: bool = false,

    fn walk(self: *Scanner, dir: std.Io.Dir, depth: usize) std.mem.Allocator.Error!void {
        const prefix_len = self.id.items.len;
        defer self.id.shrinkRetainingCapacity(prefix_len);

        var it = dir.iterate();
        while (!self.truncated) {
            const item = (it.next(self.io) catch {
                self.skipped += 1;
                return;
            }) orelse return;

            switch (item.kind) {
                .directory => try self.enter(dir, item.name, depth, prefix_len),
                .file => try self.file(dir, item.name, prefix_len),
                .sym_link => {
                    // A link to a file is a file; a link to a directory is not entered.
                    const st = dir.statFile(self.io, item.name, .{}) catch {
                        self.skipped += 1;
                        continue;
                    };
                    if (st.kind == .file) try self.file(dir, item.name, prefix_len) else self.skipped += 1;
                },
                else => {},
            }
        }
    }

    fn enter(
        self: *Scanner,
        dir: std.Io.Dir,
        name: []const u8,
        depth: usize,
        prefix_len: usize,
    ) std.mem.Allocator.Error!void {
        const limits = self.options.limits;
        if (depth >= limits.max_depth) {
            self.skipped += 1;
            return;
        }
        if (self.dirs_seen >= limits.max_dirs) {
            self.truncated = true;
            return;
        }
        if (prefix_len + name.len + 1 > limits.max_id) {
            self.skipped += 1;
            return;
        }
        self.dirs_seen += 1;
        var sub = dir.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false }) catch {
            self.skipped += 1;
            return;
        };
        defer sub.close(self.io);
        try self.id.appendSlice(self.gpa, name);
        try self.id.append(self.gpa, '-');
        try self.walk(sub, depth + 1);
        self.id.shrinkRetainingCapacity(prefix_len);
    }

    fn file(
        self: *Scanner,
        dir: std.Io.Dir,
        name: []const u8,
        prefix_len: usize,
    ) std.mem.Allocator.Error!void {
        const suffix = ".desktop";
        if (!std.mem.endsWith(u8, name, suffix) or name.len == suffix.len) return;
        const limits = self.options.limits;
        if (prefix_len + name.len > limits.max_id) {
            self.skipped += 1;
            return;
        }
        try self.id.appendSlice(self.gpa, name);
        defer self.id.shrinkRetainingCapacity(prefix_len);
        // A shadowed file is not even opened.
        if (self.seen.contains(self.id.items)) return;

        if (self.files_read >= limits.max_files) {
            self.truncated = true;
            return;
        }
        self.files_read += 1;

        // The kind is checked on the open descriptor, and the open does not
        // block: a FIFO swapped in for the file is skipped, not waited on.
        const opened = sys.fs.openFile(dir.handle, name, .{ .follow_symlinks = true }) catch {
            self.skipped += 1;
            return;
        };
        defer opened.close();
        const bytes = opened.readAlloc(self.gpa, limits.max_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.skipped += 1;
                return;
            },
        };
        defer self.gpa.free(bytes);

        var parsed = entry.DesktopEntry.parse(self.gpa, bytes, self.options.entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.skipped += 1;
                return;
            },
        };
        errdefer parsed.deinit();

        const a = self.arena.allocator();
        const id = try a.dupe(u8, self.id.items);
        try self.seen.put(self.gpa, id, {});

        if (!self.passes(parsed)) {
            parsed.deinit();
            return;
        }
        const program = try programOf(a, parsed);
        try self.apps.append(self.gpa, .{
            .id = id,
            .entry = parsed,
            .dir_index = self.dir_index,
            .program = program,
        });
    }

    fn passes(self: *Scanner, e: entry.DesktopEntry) bool {
        const f = self.options.filter;
        if (e.type != .application) return false;
        if (e.hidden and !f.hidden) return false;
        if (e.no_display and !f.no_display) return false;
        if (f.terminal_only and !e.terminal) return false;
        if (f.desktops) |desktops| if (!shownIn(e, desktops)) return false;
        if (f.path) |path| if (e.try_exec) |try_exec| if (!resolves(self.io, try_exec, path)) return false;
        return true;
    }
};

fn shownIn(e: entry.DesktopEntry, desktops: []const []const u8) bool {
    if (e.only_show_in.len > 0 and !anyIn(e.only_show_in, desktops)) return false;
    return !anyIn(e.not_show_in, desktops);
}

fn anyIn(list: []const []const u8, desktops: []const []const u8) bool {
    for (list) |item| for (desktops) |d| if (std.mem.eql(u8, item, d)) return true;
    return false;
}

/// Whether `command` is an executable regular file: itself when absolute,
/// else in one of the absolute directories of `path`. Stat and access only.
fn resolves(io: std.Io, command: []const u8, path: []const u8) bool {
    if (command.len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) return false;
    if (std.fs.path.isAbsolute(command)) return isExecutable(io, std.Io.Dir.cwd(), command);
    if (std.mem.indexOfScalar(u8, command, '/') != null) return false;

    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir_path| {
        if (!std.fs.path.isAbsolute(dir_path)) continue;
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch continue;
        defer dir.close(io);
        if (isExecutable(io, dir, command)) return true;
    }
    return false;
}

fn isExecutable(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) bool {
    const st = dir.statFile(io, sub_path, .{}) catch return false;
    if (st.kind != .file) return false;
    dir.access(io, sub_path, .{ .execute = true }) catch return false;
    return true;
}

fn programOf(a: std.mem.Allocator, e: entry.DesktopEntry) std.mem.Allocator.Error!?[]const u8 {
    const text = e.exec orelse return null;
    const args = exec.argv(a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return std.fs.path.basename(args[0]);
}

/// The entry that starts the program `name` (a process name or path; only its
/// basename counts): an entry whose `TryExec` basename equals it, else one
/// whose `Exec` program does. The first in listing order wins. The `Exec`
/// pass ignores entries that run through a shell or launcher (`env`, `sh`,
/// `bash`, `flatpak`, ...): their program says nothing about what runs, and
/// they would match every idle shell. `TryExec` is not subject to this.
pub fn match(listing: Listing, name: []const u8) ?*const App {
    const wanted = std.fs.path.basename(name);
    if (wanted.len == 0) return null;
    for (listing.apps) |*a| {
        const try_exec = a.entry.try_exec orelse continue;
        if (std.mem.eql(u8, std.fs.path.basename(try_exec), wanted)) return a;
    }
    for (listing.apps) |*a| {
        const p = a.program orelse continue;
        if (isWrapper(p)) continue;
        if (std.mem.eql(u8, p, wanted)) return a;
    }
    return null;
}

const wrappers = [_][]const u8{
    "env", "sh", "bash", "zsh", "fish", "dash", "ksh", "flatpak", "snap",
};

fn isWrapper(program: []const u8) bool {
    for (wrappers) |w| if (std.mem.eql(u8, program, w)) return true;
    return false;
}

// --- tests ---

const t = std.testing;

fn write(dir: std.Io.Dir, path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(t.io, parent);
    try dir.writeFile(t.io, .{ .sub_path = path, .data = text });
}

fn app(comptime name: []const u8, comptime extra: []const u8) []const u8 {
    return "[Desktop Entry]\nType=Application\nName=" ++ name ++ "\nExec=" ++ name ++ " %F\n" ++ extra;
}

fn rootPath(a: std.mem.Allocator, dir: std.Io.Dir, sub: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(t.io, &buf);
    return std.fs.path.join(a, &.{ buf[0..n], sub });
}

const Fixture = struct {
    tmp: t.TmpDir,
    user: []u8,
    system: []u8,

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = t.tmpDir(.{}), .user = undefined, .system = undefined };
        errdefer f.tmp.cleanup();
        try f.tmp.dir.createDirPath(t.io, "user");
        try f.tmp.dir.createDirPath(t.io, "system");
        f.user = try rootPath(t.allocator, f.tmp.dir, "user");
        errdefer t.allocator.free(f.user);
        f.system = try rootPath(t.allocator, f.tmp.dir, "system");
        return f;
    }

    fn deinit(f: *Fixture) void {
        t.allocator.free(f.user);
        t.allocator.free(f.system);
        f.tmp.cleanup();
    }

    fn dirs(f: Fixture) [2][]const u8 {
        return .{ f.user, f.system };
    }
};

fn ids(listing: Listing, out: *[16][]const u8) []const []const u8 {
    for (listing.apps, 0..) |a, i| out[i] = a.id;
    return out[0..listing.apps.len];
}

test "apps: IDs from subdirectories, other files ignored, sorted" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/b.desktop", app("b", ""));
    try write(f.tmp.dir, "system/kde/open.desktop", app("open", ""));
    try write(f.tmp.dir, "system/a/b/c.desktop", app("c", ""));
    try write(f.tmp.dir, "system/readme.txt", "x");
    try write(f.tmp.dir, "system/.desktop", app("dot", ""));

    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    var buf: [16][]const u8 = undefined;
    const got = ids(l, &buf);
    try t.expectEqual(@as(usize, 3), got.len);
    try t.expectEqualStrings("a-b-c.desktop", got[0]);
    try t.expectEqualStrings("b.desktop", got[1]);
    try t.expectEqualStrings("kde-open.desktop", got[2]);
    try t.expectEqual(@as(usize, 1), l.find("b.desktop").?.dir_index);
    try t.expectEqualStrings("c", l.find("a-b-c.desktop").?.name());
    try t.expect(!l.truncated);
}

test "apps: the first dir wins, and a hidden user copy hides the app" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "user/edit.desktop", "[Desktop Entry]\nType=Application\nName=User Edit\nExec=uedit\n");
    try write(f.tmp.dir, "system/edit.desktop", app("sys-edit", ""));
    try write(f.tmp.dir, "user/gone.desktop", app("gone", "Hidden=true\n"));
    try write(f.tmp.dir, "system/gone.desktop", app("gone", ""));
    try write(f.tmp.dir, "user/quiet.desktop", app("quiet", "NoDisplay=true\n"));
    try write(f.tmp.dir, "system/quiet.desktop", app("quiet", ""));
    try write(f.tmp.dir, "system/plain.desktop", app("plain", ""));

    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    var buf: [16][]const u8 = undefined;
    const got = ids(l, &buf);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings("User Edit", l.find("edit.desktop").?.name());
    try t.expectEqual(@as(usize, 0), l.find("edit.desktop").?.dir_index);
    try t.expect(l.find("plain.desktop") != null);

    var all = try scan(t.allocator, t.io, &f.dirs(), .{ .filter = .{ .hidden = true, .no_display = true } });
    defer all.deinit();
    try t.expectEqual(@as(usize, 4), all.apps.len);
}

test "apps: a broken user file does not shadow the system one" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "user/x.desktop", "not a desktop file\n");
    try write(f.tmp.dir, "system/x.desktop", app("x", ""));

    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    try t.expectEqual(@as(usize, 1), l.apps.len);
    try t.expectEqual(@as(usize, 1), l.skipped);
}

test "apps: type, OnlyShowIn, NotShowIn and Terminal filters" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/link.desktop", "[Desktop Entry]\nType=Link\nName=l\nURL=x\n");
    try write(f.tmp.dir, "system/only.desktop", app("only", "OnlyShowIn=GNOME;KDE;\n"));
    try write(f.tmp.dir, "system/not.desktop", app("not", "NotShowIn=KDE;\n"));
    try write(f.tmp.dir, "system/tty.desktop", app("tty", "Terminal=true\n"));
    try write(f.tmp.dir, "system/any.desktop", app("any", ""));

    var none = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer none.deinit();
    try t.expectEqual(@as(usize, 4), none.apps.len);

    var kde = try scan(t.allocator, t.io, &f.dirs(), .{ .filter = .{ .desktops = &.{"KDE"} } });
    defer kde.deinit();
    try t.expect(kde.find("only.desktop") != null);
    try t.expect(kde.find("not.desktop") == null);
    try t.expectEqual(@as(usize, 3), kde.apps.len);

    var xfce = try scan(t.allocator, t.io, &f.dirs(), .{ .filter = .{ .desktops = &.{"XFCE"} } });
    defer xfce.deinit();
    try t.expect(xfce.find("only.desktop") == null);
    try t.expect(xfce.find("not.desktop") != null);

    var tty = try scan(t.allocator, t.io, &f.dirs(), .{ .filter = .{ .terminal_only = true } });
    defer tty.deinit();
    try t.expectEqual(@as(usize, 1), tty.apps.len);
    try t.expectEqualStrings("tty.desktop", tty.apps[0].id);
}

test "apps: TryExec is resolved on the given PATH by stat" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "bin");
    try f.tmp.dir.writeFile(t.io, .{
        .sub_path = "bin/present",
        .data = "#!/bin/sh\n",
        .flags = .{ .permissions = .executable_file },
    });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "bin/plain", .data = "x" });
    const bin = try rootPath(t.allocator, f.tmp.dir, "bin");
    defer t.allocator.free(bin);
    const abs = try std.fmt.allocPrint(t.allocator, "TryExec={s}/present\n", .{bin});
    defer t.allocator.free(abs);

    try write(f.tmp.dir, "system/yes.desktop", app("yes", "TryExec=present\n"));
    try write(f.tmp.dir, "system/missing.desktop", app("missing", "TryExec=absent\n"));
    try write(f.tmp.dir, "system/noexec.desktop", app("noexec", "TryExec=plain\n"));
    try write(f.tmp.dir, "system/slash.desktop", app("slash", "TryExec=../bin/present\n"));
    try write(f.tmp.dir, "system/none.desktop", app("none", ""));
    var abs_file: [512]u8 = undefined;
    const abs_text = try std.fmt.bufPrint(&abs_file, "[Desktop Entry]\nType=Application\nName=abs\nExec=abs\n{s}", .{abs});
    try write(f.tmp.dir, "system/abs.desktop", abs_text);

    const path = try std.fmt.allocPrint(t.allocator, "relative:/nonexistent:{s}", .{bin});
    defer t.allocator.free(path);
    var l = try scan(t.allocator, t.io, &f.dirs(), .{ .filter = .{ .path = path } });
    defer l.deinit();
    var buf: [16][]const u8 = undefined;
    const got = ids(l, &buf);
    try t.expectEqual(@as(usize, 3), got.len);
    try t.expectEqualStrings("abs.desktop", got[0]);
    try t.expectEqualStrings("none.desktop", got[1]);
    try t.expectEqualStrings("yes.desktop", got[2]);

    var unchecked = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer unchecked.deinit();
    try t.expectEqual(@as(usize, 6), unchecked.apps.len);
}

test "apps: directory link loops, oversized and non-regular files are skipped" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/ok.desktop", app("ok", ""));
    try write(f.tmp.dir, "system/dir/inner.desktop", app("inner", ""));
    try f.tmp.dir.symLink(t.io, "..", "system/dir/loop", .{ .is_directory = true });
    try f.tmp.dir.symLink(t.io, "ok.desktop", "system/linked.desktop", .{});
    try f.tmp.dir.symLink(t.io, "nowhere.desktop", "system/dangling.desktop", .{});
    try f.tmp.dir.createDirPath(t.io, "system/folder.desktop");
    const big = try t.allocator.alloc(u8, 300 << 10);
    defer t.allocator.free(big);
    @memset(big, '#');
    try write(f.tmp.dir, "system/big.desktop", big);

    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    var buf: [16][]const u8 = undefined;
    const got = ids(l, &buf);
    try t.expectEqual(@as(usize, 3), got.len);
    try t.expectEqualStrings("dir-inner.desktop", got[0]);
    try t.expectEqualStrings("linked.desktop", got[1]);
    try t.expectEqualStrings("ok.desktop", got[2]);
    try t.expect(l.skipped >= 3);
    try t.expect(!l.truncated);
}

extern "c" fn mkfifoat(dir: sys.c.fd_t, path: [*:0]const u8, mode: sys.c.mode_t) c_int;

test "apps: a FIFO is skipped without blocking, even one swapped in for a file" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "user/ok.desktop", app("ok", ""));
    var user = try f.tmp.dir.openDir(t.io, "user", .{});
    defer user.close(t.io);
    try t.expectEqual(@as(c_int, 0), mkfifoat(user.handle, "fifo.desktop", 0o600));
    try t.expectEqual(@as(c_int, 0), mkfifoat(user.handle, "swapped.desktop", 0o600));
    try f.tmp.dir.symLink(t.io, "fifo.desktop", "user/linked.desktop", .{});

    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    try t.expectEqual(@as(usize, 1), l.apps.len);
    try t.expectEqualStrings("ok.desktop", l.apps[0].id);
    try t.expect(l.skipped >= 1);

    // As if the directory listing had said a regular file and the FIFO came
    // after: the file itself is opened and refused.
    var s: Scanner = .{
        .gpa = t.allocator,
        .io = t.io,
        .options = .{},
        .arena = .init(t.allocator),
    };
    defer {
        s.seen.deinit(t.allocator);
        s.id.deinit(t.allocator);
        s.apps.deinit(t.allocator);
        s.arena.deinit();
    }
    try s.file(user, "swapped.desktop", 0);
    try t.expectEqual(@as(usize, 1), s.skipped);
    try t.expectEqual(@as(usize, 0), s.apps.items.len);
}

test "apps: limits on files, depth and directories" {
    var f = try Fixture.init();
    defer f.deinit();
    inline for (.{ "a", "b", "c", "d" }) |n| try write(f.tmp.dir, "system/" ++ n ++ ".desktop", app(n, ""));
    var few = try scan(t.allocator, t.io, &f.dirs(), .{ .limits = .{ .max_files = 2 } });
    defer few.deinit();
    try t.expectEqual(@as(usize, 2), few.apps.len);
    try t.expect(few.truncated);

    try write(f.tmp.dir, "user/l1/l2/l3/deep.desktop", app("deep", ""));
    var shallow = try scan(t.allocator, t.io, &f.dirs(), .{ .limits = .{ .max_depth = 2 } });
    defer shallow.deinit();
    try t.expect(shallow.find("l1-l2-l3-deep.desktop") == null);
    try t.expect(!shallow.truncated);
    try t.expect(shallow.skipped >= 1);
    try t.expect(shallow.find("a.desktop") != null);

    var deep = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer deep.deinit();
    try t.expect(deep.find("l1-l2-l3-deep.desktop") != null);

    var dirs_cap = try scan(t.allocator, t.io, &f.dirs(), .{ .limits = .{ .max_dirs = 1 } });
    defer dirs_cap.deinit();
    try t.expect(dirs_cap.truncated);
}

test "apps: a missing directory is skipped" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/a.desktop", app("a", ""));
    const dirs = [_][]const u8{ "/nonexistent/applications", f.system };
    var l = try scan(t.allocator, t.io, &dirs, .{});
    defer l.deinit();
    try t.expectEqual(@as(usize, 1), l.apps.len);
    try t.expectEqual(@as(usize, 1), l.skipped);
}

test "apps: allocation failures leave nothing behind" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "user/a.desktop", app("a", "TryExec=a\n"));
    try write(f.tmp.dir, "system/d/b.desktop", app("b", ""));
    const Run = struct {
        fn run(a: std.mem.Allocator, dirs: []const []const u8) !void {
            var l = try scan(a, t.io, dirs, .{});
            l.deinit();
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Run.run, .{@as([]const []const u8, &f.dirs())});
}

test "apps: match by TryExec, then by Exec program" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/vim.desktop", "[Desktop Entry]\nType=Application\nName=Vim\nExec=vim %F\nTryExec=/usr/bin/vim\nTerminal=true\n");
    try write(f.tmp.dir, "system/htop.desktop", "[Desktop Entry]\nType=Application\nName=htop\nExec=/usr/bin/htop\nTerminal=true\n");
    try write(f.tmp.dir, "system/xterm.desktop", "[Desktop Entry]\nType=Application\nName=XTerm\nExec=xterm\n");
    try write(f.tmp.dir, "system/bad.desktop", "[Desktop Entry]\nType=Application\nName=bad\nExec=\"unterminated\n");

    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    try t.expectEqualStrings("vim.desktop", match(l, "vim").?.id);
    try t.expectEqualStrings("vim.desktop", match(l, "/usr/local/bin/vim").?.id);
    try t.expectEqualStrings("htop.desktop", match(l, "htop").?.id);
    try t.expectEqualStrings("xterm.desktop", match(l, "xterm").?.id);
    try t.expect(match(l, "nano") == null);
    try t.expect(match(l, "") == null);
    try t.expect(match(l, "/") == null);
}

test "apps: names keep control characters for the consumer to strip" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/esc.desktop", "[Desktop Entry]\nType=Application\nName=a\x1b[2Jb\nExec=esc\n");
    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    try t.expectEqual(@as(usize, 1), l.apps.len);
    try t.expectEqualStrings("a\x1b[2Jb", l.apps[0].name());
}

test "apps: a too-deep user subtree does not stop the system directory" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "user/1/2/3/4/5/6/7/8/9/deep.desktop", app("deep", ""));
    try write(f.tmp.dir, "system/sys.desktop", app("sys", ""));
    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    try t.expect(l.find("sys.desktop") != null);
    try t.expect(l.find("1-2-3-4-5-6-7-8-9-deep.desktop") == null);
    try t.expect(!l.truncated);
}

test "apps: match ignores shell and launcher wrappers in Exec" {
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "system/job.desktop", "[Desktop Entry]\nType=Application\nName=Job\nExec=bash -c \"make; read\"\n");
    try write(f.tmp.dir, "system/fp.desktop", "[Desktop Entry]\nType=Application\nName=Fp\nExec=flatpak run org.x.Y\n");
    try write(f.tmp.dir, "system/shell.desktop", "[Desktop Entry]\nType=Application\nName=Sh\nExec=x\nTryExec=bash\n");
    var l = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer l.deinit();
    try t.expectEqualStrings("shell.desktop", match(l, "bash").?.id);
    try t.expect(match(l, "flatpak") == null);
    try t.expect(match(l, "sh") == null);
}

test "apps: PATH prefix directories are listed only when added, and read once" {
    var f: Fixture = try .init();
    defer f.deinit();
    try write(f.tmp.dir, "pfx/bin/.keep", "");
    try write(f.tmp.dir, "pfx/share/applications/x.desktop", app("X", ""));
    try write(f.tmp.dir, "system/y.desktop", app("Y", ""));
    const bin = try rootPath(t.allocator, f.tmp.dir, "pfx/bin");
    defer t.allocator.free(bin);
    const path = try std.fmt.allocPrint(t.allocator, "{s}:{s}:{s}", .{ bin, bin, bin });
    defer t.allocator.free(path);

    var without = try scan(t.allocator, t.io, &f.dirs(), .{});
    defer without.deinit();
    try t.expect(without.find("x.desktop") == null);

    // Read as a prefix of the XDG dirs already: not repeated.
    const share = try rootPath(t.allocator, f.tmp.dir, "pfx/share");
    defer t.allocator.free(share);
    const none = try prefixes.dirs(t.allocator, t.io, path, &.{share}, "applications", .{});
    defer root_mod.freePaths(t.allocator, none);
    try t.expectEqual(@as(usize, 0), none.len);

    const extra = try prefixes.dirs(t.allocator, t.io, path, &f.dirs(), "applications", .{});
    defer root_mod.freePaths(t.allocator, extra);
    try t.expectEqual(@as(usize, 1), extra.len);
    const all = [_][]const u8{ f.user, f.system, extra[0] };
    var with = try scan(t.allocator, t.io, &all, .{});
    defer with.deinit();
    try t.expect(with.find("x.desktop") != null);
    try t.expect(with.find("y.desktop") != null);
    try t.expectEqual(@as(usize, 2), with.find("x.desktop").?.dir_index);
}
