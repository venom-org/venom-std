//! Process identity is a (PID,starttime) pair. All failures close the floor.

const std = @import("std");
const os = @import("posix.zig");
const c = os.c;

pub const Ref = struct {
    pid: c.pid_t,
    start: u64,

    pub fn eql(a: Ref, b: Ref) bool {
        return a.pid == b.pid and a.start == b.start;
    }
};

pub const Stat = struct { ref: Ref, parent: c.pid_t };

pub const Chain = struct {
    refs: [66]Ref = undefined,
    len: usize = 0,
    orphan: bool = false,
    failed: bool = false,

    pub fn contains(self: Chain, r: Ref) bool {
        for (self.refs[0..self.len]) |p| if (p.eql(r)) return true;
        return false;
    }
};

pub fn parseStat(pid: c.pid_t, bytes: []const u8) !Stat {
    // comm may contain spaces, parentheses and newlines; the last ')' ends it.
    const end = std.mem.lastIndexOfScalar(u8, bytes, ')') orelse return error.InvalidStat;
    var fields = std.mem.tokenizeAny(u8, bytes[end + 1 ..], " \t\n");
    const state = fields.next() orelse return error.InvalidStat; // field 3
    if (std.mem.eql(u8, state, "Z") or std.mem.eql(u8, state, "X")) return error.ProcessGone;
    const parent = std.fmt.parseInt(
        c.pid_t,
        fields.next() orelse return error.InvalidStat,
        10,
    ) catch return error.InvalidStat;
    for (5..22) |_| _ = fields.next() orelse return error.InvalidStat;
    const start = std.fmt.parseInt(
        u64,
        fields.next() orelse return error.InvalidStat,
        10,
    ) catch return error.InvalidStat;
    return .{ .ref = .{ .pid = pid, .start = start }, .parent = parent };
}

pub fn stat(pid: c.pid_t) !Stat {
    if (!os.is_linux) return darwinStat(pid);
    var path: [64:0]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0);
    const fd = c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.ProcessGone;
    defer os.close(fd);
    var bytes: [4096]u8 = undefined;
    const n = @import("fs.zig").readAll(fd, &bytes) catch return error.ProcessGone;
    if (n == 0 or n == bytes.len) return error.ProcessGone;
    return parseStat(pid, bytes[0..n]);
}

pub fn alive(ref: Ref) bool {
    return ref.eql((stat(ref.pid) catch return false).ref);
}

pub fn walk(peer: c.pid_t, daemon: c.pid_t) Chain {
    var result: Chain = .{};
    if (peer == 0) return result;
    var pid = peer;
    while (result.len < result.refs.len) {
        const s = stat(pid) catch {
            result.orphan = true;
            result.failed = true;
            return result;
        };
        result.refs[result.len] = s.ref;
        result.len += 1;
        if (pid == daemon) {
            result.orphan = true;
            break;
        }
        if (pid <= 1) break;
        if (result.len > 64) {
            result.orphan = true;
            result.failed = true;
            break;
        }
        pid = s.parent;
    }
    // Detect a vanished/recycled peer even on kernels without SO_PEERPIDFD.
    if (result.len > 0 and !alive(result.refs[0])) {
        result.orphan = true;
        result.failed = true;
    }
    return result;
}

pub fn peerPid(fd: c.fd_t) c.pid_t {
    if (os.is_linux) {
        var cred: extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t } = undefined;
        var len: c.socklen_t = @sizeOf(@TypeOf(cred));
        if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.PEERCRED, &cred, &len) != 0 or
            len != @sizeOf(@TypeOf(cred))) return 0;
        return cred.pid;
    }
    var pid: c.pid_t = 0;
    var len: c.socklen_t = @sizeOf(c.pid_t);
    // Darwin SOL_LOCAL=0, LOCAL_PEERPID=2.
    if (c.getsockopt(fd, 0, 2, &pid, &len) != 0) return 0;
    return pid;
}

pub fn peerPidfd(fd: c.fd_t) ?c.fd_t {
    if (!os.is_linux) return null;
    var pidfd: c.fd_t = -1;
    var len: c.socklen_t = @sizeOf(c.fd_t);
    // Linux UAPI SO_PEERPIDFD (since 6.5).
    if (c.getsockopt(fd, c.SOL.SOCKET, 77, &pidfd, &len) != 0) return null;
    if (c.fcntl(pidfd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) {
        os.close(pidfd);
        return null;
    }
    return pidfd;
}

pub fn exited(pidfd: c.fd_t) bool {
    var fds = [_]c.pollfd{.{ .fd = pidfd, .events = c.POLL.IN, .revents = 0 }};
    os.poll(&fds, 0) catch return true;
    return fds[0].revents != 0;
}

pub fn subreaper() !void {
    if (os.is_linux and
        prctl(36, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 0)
        return error.SubreaperFailed;
}

extern "c" fn prctl(c_int, ...) c_int;

// Darwin's `struct kinfo_proc` (sys/sysctl.h), as sysctl KERN_PROC_PID
// returns it on 64-bit macOS: only the fields read here, at their offsets.
const KinfoProc = extern struct {
    /// kp_proc.p_starttime (struct timeval).
    start_sec: i64,
    start_usec: i32,
    _pad0: [28]u8,
    /// kp_proc.p_pid.
    pid: i32,
    _pad1: [516]u8,
    /// kp_eproc.e_ppid.
    ppid: i32,
    _pad2: [84]u8,
};

comptime {
    std.debug.assert(@sizeOf(KinfoProc) == 648);
    std.debug.assert(@offsetOf(KinfoProc, "start_usec") == 8);
    std.debug.assert(@offsetOf(KinfoProc, "pid") == 40);
    std.debug.assert(@offsetOf(KinfoProc, "ppid") == 560);
}

// sysctl KERN_PROC_PID, unlike proc_pidinfo(PROC_PIDTBSDINFO), works on
// processes of other users (login, launchd), which every ancestor chain
// on macOS passes through.
fn darwinStat(pid: c.pid_t) !Stat {
    const mib = [_]c_int{ 1, 14, 1, pid }; // CTL_KERN, KERN_PROC, KERN_PROC_PID
    var info: KinfoProc = undefined;
    var len: usize = @sizeOf(KinfoProc);
    // A missing PID succeeds with zero length.
    if (c.sysctl(&mib, mib.len, &info, &len, null, 0) != 0 or
        len != @sizeOf(KinfoProc) or
        info.pid != pid) return error.ProcessGone;
    if (info.start_sec < 0 or info.start_usec < 0 or info.ppid < 0) return error.ProcessGone;
    const start = @as(u64, @intCast(info.start_sec)) * 1_000_000 +
        @as(u64, @intCast(info.start_usec));
    return .{ .ref = .{ .pid = pid, .start = start }, .parent = info.ppid };
}

test "parseStat reads parent and start time after the last ')'" {
    // Fields 5 to 21 between the parent (4) and the start time (22).
    const mid = " 42 42 0 -1 4194304 1 2 3 4 5 6 7 8 20 0 1 0 ";
    const cases = [_]struct { bytes: []const u8, want: anyerror!Stat }{
        .{
            .bytes = "42 (sh) S 7" ++ mid ++ "12345 999 0\n",
            .want = .{ .ref = .{ .pid = 42, .start = 12345 }, .parent = 7 },
        },
        .{
            .bytes = "42 (a) b) (c\nd) R 1" ++ mid ++ "9\n",
            .want = .{ .ref = .{ .pid = 42, .start = 9 }, .parent = 1 },
        },
        .{ .bytes = "42 (sh) Z 7" ++ mid ++ "12345", .want = error.ProcessGone },
        .{ .bytes = "42 (sh) X 7" ++ mid ++ "12345", .want = error.ProcessGone },
        .{ .bytes = "42 (sh) S 7" ++ mid, .want = error.InvalidStat },
        .{ .bytes = "42 (sh) S x" ++ mid ++ "12345", .want = error.InvalidStat },
        .{ .bytes = "42 (sh) S 7" ++ mid ++ "-1", .want = error.InvalidStat },
        .{ .bytes = "42 (sh S 7" ++ mid ++ "12345", .want = error.InvalidStat },
        .{ .bytes = "42 (sh)", .want = error.InvalidStat },
    };
    for (cases) |case| {
        const got = parseStat(42, case.bytes);
        if (case.want) |want| {
            try std.testing.expectEqual(want, try got);
        } else |err| try std.testing.expectError(err, got);
    }
}
