//! Files and directories through libc.

const std = @import("std");
const posix = @import("posix.zig");
const c = posix.c;
const is_linux = posix.is_linux;

pub const Stat = struct { mode: u32, uid: u32, nlink: u64, size: u64 };

pub fn statAt(dir: c.fd_t, path: [:0]const u8, flags: u32) !Stat {
    return stat(dir, path, flags) catch |err| switch (err) {
        error.FileNotFound => error.FileNotFound,
        else => error.InsecurePath,
    };
}

/// statx(2) on Linux, fstatat(2) elsewhere. `path` empty with `AT.EMPTY_PATH`
/// on Linux is the descriptor `dir` itself.
fn stat(dir: c.fd_t, path: [:0]const u8, flags: u32) Error!Stat {
    if (is_linux) {
        var st: std.os.linux.Statx = undefined;
        if (c.statx(
            dir,
            path,
            flags,
            .{ .TYPE = true, .MODE = true, .UID = true, .NLINK = true, .SIZE = true },
            &st,
        ) < 0) return fail();
        return .{ .mode = st.mode, .uid = st.uid, .nlink = st.nlink, .size = st.size };
    } else {
        var st: c.Stat = undefined;
        if (c.fstatat(dir, path, &st, @intCast(flags)) < 0) return fail();
        return fromStat(st);
    }
}

fn fromStat(st: c.Stat) Stat {
    return .{
        .mode = st.mode,
        .uid = st.uid,
        .nlink = st.nlink,
        .size = @intCast(st.size),
    };
}

/// fstat(2): what the open descriptor `fd` is, whatever its name points at now.
pub fn fstat(fd: c.fd_t) Error!Stat {
    if (is_linux) return stat(fd, "", c.AT.EMPTY_PATH);
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) < 0) return fail();
    return fromStat(st);
}

/// What the file helpers below report. `Symlink` is a symlink (or a
/// non-directory) where a directory was expected, or a symlink they would not
/// follow.
pub const Error = error{
    AccessDenied,
    Symlink,
    FileNotFound,
    FileTooBig,
    InvalidPath,
    /// Not a regular file: a directory, FIFO, socket or device.
    NotFile,
    Unexpected,
};

/// The error for the errno of the libc call that just failed.
fn fail() Error {
    return switch (c.errno(@as(c_int, -1))) {
        .LOOP, .NOTDIR => error.Symlink,
        .ACCES, .PERM, .ROFS => error.AccessDenied,
        .NOENT => error.FileNotFound,
        else => error.Unexpected,
    };
}

/// write(2) until all of `bytes` is written, retrying short writes and EINTR.
pub fn writeAll(fd: c.fd_t, bytes: []const u8) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n < 0) return fail();
        if (n == 0) return error.Unexpected;
        rest = rest[@intCast(n)..];
    }
}

/// read(2) until `buf` is full or the file ends, retrying EINTR. Returns the
/// length read.
pub fn readAll(fd: c.fd_t, buf: []u8) Error!usize {
    var len: usize = 0;
    while (len < buf.len) {
        const n = c.read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n < 0) return fail();
        if (n == 0) break;
        len += @intCast(n);
    }
    return len;
}

pub const OpenOptions = struct {
    /// Follow a symlink at the name. Off, one fails with `Symlink`.
    follow_symlinks: bool = false,
};

/// A regular file open for reading, and what fstat said about it.
pub const File = struct {
    fd: c.fd_t,
    stat: Stat,

    pub fn close(self: File) void {
        posix.close(self.fd);
    }

    /// The rest of the file. More than `max` bytes fails with `FileTooBig`.
    /// The caller frees the result.
    pub fn readAlloc(
        self: File,
        gpa: std.mem.Allocator,
        max: usize,
    ) (Error || error{OutOfMemory})![]u8 {
        if (self.stat.size > max) return error.FileTooBig;
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        while (list.items.len <= max) {
            try list.ensureUnusedCapacity(gpa, @min(max + 1 - list.items.len, 64 * 1024));
            const free = list.unusedCapacitySlice();
            const n = try readAll(self.fd, free[0..@min(free.len, max + 1 - list.items.len)]);
            if (n == 0) break;
            list.items.len += n;
        }
        if (list.items.len > max) return error.FileTooBig;
        return list.toOwnedSlice(gpa);
    }
};

/// Opens `name` in `dir` (`c.AT.FDCWD` for a path) for reading and checks, on
/// the open descriptor, that it is a regular file; anything else fails with
/// `NotFile`. The kind is read from the descriptor, so a file swapped in after
/// a check on the name cannot slip through, and the open never blocks, so a
/// FIFO or a device fails here instead of hanging the caller. Close the
/// result.
pub fn openFile(dir: c.fd_t, name: []const u8, options: OpenOptions) Error!File {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPath;
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return error.InvalidPath;
    const fd = c.openat(
        dir,
        z,
        .{
            .ACCMODE = .RDONLY,
            .NOFOLLOW = !options.follow_symlinks,
            .CLOEXEC = true,
            .NONBLOCK = true,
            .NOCTTY = true,
        },
    );
    if (fd < 0) return fail();
    errdefer posix.close(fd);
    const st = try fstat(fd);
    if (st.mode & c.S.IFMT != c.S.IFREG) return error.NotFile;
    return .{ .fd = fd, .stat = st };
}

/// The whole of `name` in `dir` (`c.AT.FDCWD` for a path): `openFile`, so a
/// regular file only, never through a symlink at `name` and never blocking.
/// More than `max` bytes fails with `FileTooBig`. The caller frees the result.
pub fn readFileBounded(
    gpa: std.mem.Allocator,
    dir: c.fd_t,
    name: [:0]const u8,
    max: usize,
) (Error || error{OutOfMemory})![]u8 {
    const file = try openFile(dir, name, .{});
    defer file.close();
    return file.readAlloc(gpa, max);
}

/// `mkdir -p path`: creates each missing directory with `mode` (the umask
/// applies), following symlinks on the way like mkdir(1) does.
pub fn makeDirs(path: []const u8, mode: c.mode_t) Error!void {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.InvalidPath;
    var i: usize = 1;
    while (i <= z.len) : (i += 1) {
        if (i != z.len and z[i] != '/') continue;
        const saved = z[i];
        z[i] = 0;
        defer z[i] = saved;
        if (c.mkdir(z[0..i :0], mode) != 0 and c.errno(@as(c_int, -1)) != .EXIST) return fail();
    }
}

/// Like `makeDirs`, but walks `path` one component at a time from `/` (or the
/// working directory) without following a symlink, and refuses `..`. Returns
/// the last directory, open; the caller closes it.
pub fn makeDirsNoFollow(path: []const u8, mode: c.mode_t) Error!c.fd_t {
    var fd = c.open(
        if (std.fs.path.isAbsolute(path)) "/" else ".",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
    );
    if (fd < 0) return fail();
    errdefer posix.close(fd);

    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
        var buf: [std.fs.max_name_bytes + 1]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{part}, 0) catch
            return error.InvalidPath;
        const flags: c.O = .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        };
        var next = c.openat(fd, z, flags);
        if (next < 0 and c.errno(next) == .NOENT) {
            if (c.mkdirat(fd, z, mode) != 0 and c.errno(@as(c_int, -1)) != .EXIST) return fail();
            next = c.openat(fd, z, flags);
        }
        if (next < 0) return fail();
        posix.close(fd);
        fd = next;
    }
    return fd;
}

pub const WriteOptions = struct {
    /// Mode of the new file; the umask applies.
    mode: c.mode_t = 0o600,
    /// fsync before the rename, so that after a crash the file holds the old
    /// bytes or the new ones.
    sync: bool = false,
    /// `writeFileAtomic` only: create missing parent directories with this
    /// mode (`makeDirs`). Null: the parent must exist.
    dir_mode: ?c.mode_t = null,
};

/// Replaces `name` in `dir` with `bytes`: writes a temporary `.<name>.<pid>.tmp`
/// beside it, then renames that over `name`, so a reader sees the old file or
/// the new one, never a part. A symlink at `name` is replaced, not followed. On
/// failure the temporary file is gone and `name` is untouched.
pub fn writeFileAtomicAt(
    dir: c.fd_t,
    name: [:0]const u8,
    bytes: []const u8,
    options: WriteOptions,
) Error!void {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidPath;
    var buf: [std.fs.max_name_bytes + 32]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&buf, ".{s}.{d}.tmp", .{ name, c.getpid() }, 0) catch
        return error.InvalidPath;
    return replace(dir, tmp, name, bytes, options);
}

/// `writeFileAtomicAt` for a path.
pub fn writeFileAtomic(path: []const u8, bytes: []const u8, options: WriteOptions) Error!void {
    const name = std.fs.path.basename(path);
    if (name.len == 0 or !std.mem.endsWith(u8, path, name)) return error.InvalidPath;
    const parent = path[0 .. path.len - name.len];
    if (options.dir_mode) |mode| if (parent.len > 0) try makeDirs(parent, mode);

    var final_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const final = std.fmt.bufPrintSentinel(&final_buf, "{s}", .{path}, 0) catch
        return error.InvalidPath;
    var tmp_buf: [std.fs.max_path_bytes + 32:0]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(
        &tmp_buf,
        "{s}.{s}.{d}.tmp",
        .{ parent, name, c.getpid() },
        0,
    ) catch return error.InvalidPath;
    return replace(c.AT.FDCWD, tmp, final, bytes, options);
}

fn replace(
    dir: c.fd_t,
    tmp: [:0]const u8,
    final: [:0]const u8,
    bytes: []const u8,
    options: WriteOptions,
) Error!void {
    // A stale one is left by a crash of an earlier process with this PID.
    _ = c.unlinkat(dir, tmp, 0);
    const fd = c.openat(
        dir,
        tmp,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
        options.mode,
    );
    if (fd < 0) return fail();
    var renamed = false;
    defer if (!renamed) {
        _ = c.unlinkat(dir, tmp, 0);
    };

    {
        defer posix.close(fd);
        try writeAll(fd, bytes);
        if (options.sync and c.fsync(fd) != 0) return fail();
    }

    if (c.renameat(dir, tmp, dir, final) != 0) return fail();
    renamed = true;
}

test "writeFileAtomic replaces a file and a symlink, creates parents, leaves no temp" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/a/b/state.json", .{root});

    try std.testing.expectError(error.FileNotFound, writeFileAtomic(path, "x", .{}));
    try writeFileAtomic(path, "first", .{ .dir_mode = 0o700 });
    try writeFileAtomic(path, "second", .{ .sync = true });
    const a = std.testing.allocator;
    const read = try readFileBounded(a, tmp.dir.handle, "a/b/state.json", 6);
    defer a.free(read);
    try std.testing.expectEqualStrings("second", read);
    const st = try statAt(tmp.dir.handle, "a/b/state.json", 0);
    try std.testing.expectEqual(@as(u32, 0o600), st.mode & 0o777);

    // A symlink at the name is replaced; its target is left alone.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target", .data = "keep" });
    try tmp.dir.symLink(std.testing.io, "target", "link", .{});
    try writeFileAtomicAt(tmp.dir.handle, "link", "new", .{});
    const kept = try readFileBounded(a, tmp.dir.handle, "target", 16);
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
    const replaced = try readFileBounded(a, tmp.dir.handle, "link", 16);
    defer a.free(replaced);
    try std.testing.expectEqualStrings("new", replaced);

    var it = tmp.dir.iterate();
    while (try it.next(std.testing.io)) |entry|
        try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".tmp"));
}

test "readFileBounded: limit, missing file, symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "12345" });
    try tmp.dir.symLink(std.testing.io, "f", "l", .{});
    const all = try readFileBounded(a, tmp.dir.handle, "f", 5);
    defer a.free(all);
    try std.testing.expectEqualStrings("12345", all);
    try std.testing.expectError(error.FileTooBig, readFileBounded(a, tmp.dir.handle, "f", 4));
    try std.testing.expectError(error.FileNotFound, readFileBounded(a, tmp.dir.handle, "n", 4));
    try std.testing.expectError(error.Symlink, readFileBounded(a, tmp.dir.handle, "l", 9));
}

extern "c" fn mkfifoat(dir: c.fd_t, path: [*:0]const u8, mode: c.mode_t) c_int;

test "openFile: only regular files, checked on the descriptor, without blocking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const dir = tmp.dir.handle;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "12345" });
    try tmp.dir.symLink(std.testing.io, "f", "l", .{});
    try tmp.dir.createDir(std.testing.io, "d", .default_dir);
    try std.testing.expectEqual(@as(c_int, 0), mkfifoat(dir, "p", 0o600));
    try tmp.dir.symLink(std.testing.io, "p", "lp", .{});

    const f = try openFile(dir, "f", .{});
    defer f.close();
    try std.testing.expectEqual(@as(u64, 5), f.stat.size);
    try std.testing.expectEqual(@as(u64, 1), f.stat.nlink);
    try std.testing.expectError(error.FileTooBig, f.readAlloc(a, 4));

    // A symlink is refused unless asked for; then its target is checked.
    try std.testing.expectError(error.Symlink, openFile(dir, "l", .{}));
    const l = try openFile(dir, "l", .{ .follow_symlinks = true });
    defer l.close();
    const bytes = try l.readAlloc(a, 5);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("12345", bytes);

    // A FIFO with no writer would block a plain open.
    try std.testing.expectError(error.NotFile, openFile(dir, "p", .{}));
    try std.testing.expectError(error.NotFile, openFile(dir, "lp", .{ .follow_symlinks = true }));
    try std.testing.expectError(error.NotFile, readFileBounded(a, dir, "p", 9));
    try std.testing.expectError(error.NotFile, openFile(dir, "d", .{}));
    try std.testing.expectError(error.InvalidPath, openFile(dir, "", .{}));
    try std.testing.expectError(error.InvalidPath, openFile(dir, "f\x00", .{}));
}

test "makeDirs follows symlinks, makeDirsNoFollow refuses them and .." {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    try tmp.dir.createDir(std.testing.io, "real", .default_dir);
    try tmp.dir.symLink(std.testing.io, "real", "link", .{});
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    try makeDirs(try std.fmt.bufPrint(&buf, "{s}/link/x/y", .{root}), 0o700);
    _ = try statAt(tmp.dir.handle, "real/x/y", 0);
    const fd = try makeDirsNoFollow(try std.fmt.bufPrint(&buf, "{s}/real/p/q", .{root}), 0o700);
    posix.close(fd);
    _ = try statAt(tmp.dir.handle, "real/p/q", 0);
    try std.testing.expectError(
        error.Symlink,
        makeDirsNoFollow(try std.fmt.bufPrint(&buf, "{s}/link/z", .{root}), 0o700),
    );
    try std.testing.expectError(
        error.InvalidPath,
        makeDirsNoFollow(try std.fmt.bufPrint(&buf, "{s}/real/../real", .{root}), 0o700),
    );
}
