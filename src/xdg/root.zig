//! xdg: XDG base directories and the tool directory each tool keeps in them.
//!
//! Every tool has its own directory directly under each XDG base, with no
//! shared parent:
//!
//! | Kind      | Base (env, then fallback)           | Tool directory                     |
//! |-----------|-------------------------------------|------------------------------------|
//! | `config`  | `$XDG_CONFIG_HOME`, `~/.config`      | `<base>/<tool>`                    |
//! | `data`    | `$XDG_DATA_HOME`, `~/.local/share`   | `<base>/<tool>`                    |
//! | `state`   | `$XDG_STATE_HOME`, `~/.local/state`  | `<base>/<tool>`                    |
//! | `cache`   | `$XDG_CACHE_HOME`, `~/.cache`        | `<base>/<tool>`                    |
//! | `runtime` | `$XDG_RUNTIME_DIR`                  | `<base>/<tool>`                    |
//! | `runtime` | `${TMPDIR:-/tmp}` (shared)          | `<base>/<tool>-<uid>`              |
//!
//! So venomx reads `~/.config/venomx/config.json`, keeps its state and audit
//! log in `~/.local/state/venomx/` and listens on
//! `$XDG_RUNTIME_DIR/venomx/venomx.sock`. `toolPath` builds every one of these.
//! The system-wide config directories in `$XDG_CONFIG_DIRS` (`/etc/xdg` by
//! default) use the same `<dir>/<tool>` layout; `configDirs` lists them.
//!
//! The data directories (`$XDG_DATA_HOME`, then `$XDG_DATA_DIRS`, default
//! `/usr/local/share:/usr/share`) are listed by `dataDirs`, for lookups such as
//! `applications/` and `icons/`. Desktop files are read with `DesktopEntry`
//! (built on the group-generic `keyfile` parser), and `exec.argv` turns their
//! `Exec` value into an argument vector without ever building a shell string.
//! `prefixes.dirs` derives extra data directories from `PATH` (`<prefix>/bin`
//! adds `<prefix>/share`) for callers that opt in; `dataDirs` never includes them.
//!
//! Following the XDG spec, an unset, empty or relative variable is ignored.
//!
//! The environment is supplied by the caller (normally
//! `process.Init.minimal.environ`) so the module has no hidden global state.
//! Files are read through `sys`, which links libc. Returned paths belong to the
//! caller's allocator.

const std = @import("std");

pub const keyfile = @import("keyfile.zig");
pub const exec = @import("exec.zig");
pub const entry = @import("entry.zig");
pub const apps = @import("apps.zig");
pub const DesktopEntry = entry.DesktopEntry;
pub const icons = @import("icons.zig");
pub const prefixes = @import("prefixes.zig");

test {
    _ = keyfile;
    _ = exec;
    _ = entry;
    _ = apps;
    _ = icons;
    _ = prefixes;
}

pub const Kind = enum { config, data, state, cache, runtime };

pub const Options = struct {
    environ: ?std.process.Environ = null,
    /// Overrides `$HOME`. Callers with libc can pass the passwd entry when
    /// `$HOME` is unset.
    home: ?[]const u8 = null,
    /// Real user ID, used by the runtime fallback `${TMPDIR:-/tmp}/<tool>-<uid>`.
    uid: u32,
};

/// The XDG base directory itself, e.g. `~/.local/state`. For `.runtime` it is
/// `$XDG_RUNTIME_DIR`, or `${TMPDIR:-/tmp}` without it, which is shared by
/// every user: `toolPath` then uses `<tmp>/<tool>-<uid>` as the tool directory.
pub fn base(gpa: std.mem.Allocator, kind: Kind, options: Options) ![]u8 {
    const key: [:0]const u8, const fallback: []const u8 = switch (kind) {
        .config => .{ "XDG_CONFIG_HOME", ".config" },
        .data => .{ "XDG_DATA_HOME", ".local/share" },
        .state => .{ "XDG_STATE_HOME", ".local/state" },
        .cache => .{ "XDG_CACHE_HOME", ".cache" },
        .runtime => return gpa.dupe(u8, runtimeBase(options).dir),
    };
    if (absolute(env(options.environ, key))) |dir| return gpa.dupe(u8, trimSlash(dir));
    const home = absolute(
        options.home orelse env(options.environ, "HOME"),
    ) orelse return error.NoHome;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), fallback });
}

/// The tool directory for `kind` (see the table above), or the file `name`
/// in it. `name` must be a single path component, e.g.
/// `toolPath(.config, "venomx", "config.json")` is
/// `~/.config/venomx/config.json`.
pub fn toolPath(
    gpa: std.mem.Allocator,
    kind: Kind,
    tool: []const u8,
    name: ?[]const u8,
    options: Options,
) ![]u8 {
    if (!validTool(tool)) return error.InvalidTool;
    if (name) |n| if (!validName(n)) return error.InvalidName;
    const b = try base(gpa, kind, options);
    defer gpa.free(b);
    var uid_buf: [11]u8 = undefined;
    const uid = if (kind == .runtime and runtimeBase(options).shared)
        try std.fmt.bufPrint(&uid_buf, "-{d}", .{options.uid})
    else
        "";
    const slash = if (name != null) "/" else "";
    return std.fmt.allocPrint(gpa, "{s}/{s}{s}{s}{s}", .{ b, tool, uid, slash, name orelse "" });
}

/// The system-wide config paths for `tool`, highest priority first:
/// `<dir>/<tool>[/<name>]` for each absolute `$XDG_CONFIG_DIRS` entry, or
/// `/etc/xdg` when the variable is unset or empty. Free with `freePaths`.
pub fn configDirs(
    gpa: std.mem.Allocator,
    tool: []const u8,
    name: ?[]const u8,
    options: Options,
) ![][]u8 {
    if (!validTool(tool)) return error.InvalidTool;
    if (name) |n| if (!validName(n)) return error.InvalidName;
    const dirs = nonempty(env(options.environ, "XDG_CONFIG_DIRS")) orelse "/etc/xdg";
    var list: std.ArrayList([]u8) = .empty;
    defer list.deinit(gpa);
    errdefer for (list.items) |p| gpa.free(p);
    const slash = if (name != null) "/" else "";
    var it = std.mem.splitScalar(u8, dirs, ':');
    while (it.next()) |item| {
        const dir = std.mem.trimEnd(u8, absolute(item) orelse continue, "/");
        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(
            try std.fmt.allocPrint(gpa, "{s}/{s}{s}{s}", .{ dir, tool, slash, name orelse "" }),
        );
    }
    return list.toOwnedSlice(gpa);
}

/// The data search path, highest priority first: `<dir>[/<subdir>]` for
/// `$XDG_DATA_HOME` (or `~/.local/share`; left out when there is no home), then
/// each absolute `$XDG_DATA_DIRS` entry, or `/usr/local/share` and `/usr/share`
/// when the variable is unset or empty. `subdir` is one path component such as
/// `applications`. Free with `freePaths`.
pub fn dataDirs(gpa: std.mem.Allocator, subdir: ?[]const u8, options: Options) ![][]u8 {
    if (subdir) |n| if (!validName(n)) return error.InvalidName;
    const dirs = nonempty(env(options.environ, "XDG_DATA_DIRS")) orelse "/usr/local/share:/usr/share";
    var list: std.ArrayList([]u8) = .empty;
    defer list.deinit(gpa);
    errdefer for (list.items) |p| gpa.free(p);
    const slash = if (subdir != null) "/" else "";
    if (base(gpa, .data, options)) |home_dir| {
        defer gpa.free(home_dir);
        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(
            try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ home_dir, slash, subdir orelse "" }),
        );
    } else |err| if (err != error.NoHome) return err;
    var it = std.mem.splitScalar(u8, dirs, ':');
    while (it.next()) |item| {
        const dir = trimSlash(absolute(item) orelse continue);
        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(
            try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ if (dir.len == 1) "" else dir, slash, subdir orelse "" }),
        );
    }
    return list.toOwnedSlice(gpa);
}

pub fn freePaths(gpa: std.mem.Allocator, paths: []const []u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

pub const SocketOptions = struct {
    socket: ?[]const u8 = null,
    environ: ?std.process.Environ = null,
    uid: u32,
};

/// Socket path, in order: `--socket`, then `$<TOOL>_SOCKET`, then the server
/// `$<TOOL>_SERVER` names (empty counts as unset), then
/// `<runtime tool directory>/<tool>.sock`. `--server` is `serverSocket`.
pub fn socketPath(gpa: std.mem.Allocator, tool: []const u8, options: SocketOptions) ![:0]u8 {
    if (!validTool(tool)) return error.InvalidTool;
    var key: [40]u8 = undefined;
    if (options.socket orelse env(options.environ, try envKey(&key, tool, "_SOCKET"))) |p| {
        if (p.len == 0 or std.mem.indexOfScalar(u8, p, 0) != null) return error.InvalidPath;
        return gpa.dupeSentinel(u8, p, 0);
    }
    const named = nonempty(env(options.environ, try envKey(&key, tool, "_SERVER")));
    return serverSocket(gpa, tool, named orelse tool, .{
        .environ = options.environ,
        .uid = options.uid,
    });
}

/// The socket of the server called `name`: `<runtime tool directory>/<name>.sock`.
/// The default server's name is the tool's.
pub fn serverSocket(
    gpa: std.mem.Allocator,
    tool: []const u8,
    name: []const u8,
    options: Options,
) ![:0]u8 {
    if (!validServer(name)) return error.InvalidServer;
    const dir = try toolPath(gpa, .runtime, tool, null, options);
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}/{s}.sock", .{ dir, name }, 0);
}

/// A server name: 1 to 64 of `A-Z`, `a-z`, `0-9`, `-` and `_`, not starting
/// with `-`. No dot, so the files next to a socket never collide with those
/// of another server.
pub fn validServer(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-') return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    return true;
}

pub fn lockPath(gpa: std.mem.Allocator, socket: []const u8) ![:0]u8 {
    return siblingPath(gpa, socket, "lock");
}

/// `<socket without .sock>.<suffix>`: files that live next to a daemon's
/// socket (lock, status) and so follow `--socket` overrides.
pub fn siblingPath(gpa: std.mem.Allocator, socket: []const u8, suffix: []const u8) ![:0]u8 {
    const stem = if (std.mem.endsWith(u8, socket, ".sock")) socket[0 .. socket.len - 5] else socket;
    return std.fmt.allocPrintSentinel(gpa, "{s}.{s}", .{ stem, suffix }, 0);
}

/// `<TOOL><suffix>`, the name of a tool's environment variable: the tool name
/// upper-cased with `-` as `_`, e.g. `VENOM_ECHO_SOCKET`. Fails when it does
/// not fit in `buf` with its terminating zero.
pub fn envKey(buf: []u8, tool: []const u8, suffix: []const u8) error{InvalidTool}![:0]const u8 {
    const len = tool.len + suffix.len;
    if (len >= buf.len) return error.InvalidTool;
    for (tool, 0..) |ch, i| buf[i] = if (ch == '-') '_' else std.ascii.toUpper(ch);
    @memcpy(buf[tool.len..len], suffix);
    buf[len] = 0;
    return buf[0..len :0];
}

/// A tool name, and a grant namespace: `^[a-z][a-z0-9-]{0,31}$`.
pub fn validTool(tool: []const u8) bool {
    if (tool.len == 0 or tool.len > 32 or tool[0] < 'a' or tool[0] > 'z') return false;
    for (tool[1..]) |ch| if (!(ch >= 'a' and ch <= 'z') and
        !std.ascii.isDigit(ch) and
        ch != '-') return false;
    return true;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or
        name.len > 255 or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

/// `$XDG_RUNTIME_DIR`, else `${TMPDIR:-/tmp}`, which other users share.
fn runtimeBase(options: Options) struct { dir: []const u8, shared: bool } {
    if (nonempty(env(options.environ, "XDG_RUNTIME_DIR"))) |dir|
        return .{ .dir = trimSlash(dir), .shared = false };
    const tmp = nonempty(env(options.environ, "TMPDIR")) orelse "/tmp";
    return .{ .dir = trimSlash(tmp), .shared = true };
}

fn env(environ: ?std.process.Environ, key: [:0]const u8) ?[]const u8 {
    return if (environ) |e| e.getPosix(key) else null;
}

fn nonempty(value: ?[]const u8) ?[]const u8 {
    return if (value) |s| (if (s.len > 0) s else null) else null;
}

fn absolute(value: ?[]const u8) ?[]const u8 {
    const s = nonempty(value) orelse return null;
    return if (s[0] == '/' and std.mem.indexOfScalar(u8, s, 0) == null) s else null;
}

fn trimSlash(s: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, s, "/");
    return if (t.len == 0) "/" else t;
}

test "runtime paths: fallback, flag precedence, lock suffix and tool validation" {
    const a = std.testing.allocator;
    const p = try socketPath(a, "venom-echo", .{ .uid = 123 });
    defer a.free(p);
    try std.testing.expectEqualStrings("/tmp/venom-echo-123/venom-echo.sock", p);
    const override = try socketPath(a, "venom", .{ .uid = 123, .socket = "/a/custom" });
    defer a.free(override);
    const lock = try lockPath(a, override);
    defer a.free(lock);
    try std.testing.expectEqualStrings("/a/custom.lock", lock);
    const suffixed = try lockPath(a, p);
    defer a.free(suffixed);
    try std.testing.expectEqualStrings("/tmp/venom-echo-123/venom-echo.lock", suffixed);
    const status = try siblingPath(a, p, "status.json");
    defer a.free(status);
    try std.testing.expectEqualStrings("/tmp/venom-echo-123/venom-echo.status.json", status);
    try std.testing.expectError(error.InvalidTool, socketPath(a, "../bad", .{ .uid = 0 }));
}

test "runtime paths honor tool env, XDG, TMPDIR and empty runtime fallback" {
    const a = std.testing.allocator;
    const cases = .{
        .{
            &[_:null]?[*:0]const u8{ "VENOM_ECHO_SOCKET=/override.sock", "XDG_RUNTIME_DIR=/run/u" },
            "/override.sock",
        },
        .{
            &[_:null]?[*:0]const u8{"XDG_RUNTIME_DIR=/run/u/"},
            "/run/u/venom-echo/venom-echo.sock",
        },
        .{
            &[_:null]?[*:0]const u8{ "XDG_RUNTIME_DIR=", "TMPDIR=/custom-tmp" },
            "/custom-tmp/venom-echo-42/venom-echo.sock",
        },
        .{ &[_:null]?[*:0]const u8{"TMPDIR="}, "/tmp/venom-echo-42/venom-echo.sock" },
        .{
            &[_:null]?[*:0]const u8{ "VENOM_ECHO_SERVER=work", "XDG_RUNTIME_DIR=/run/u" },
            "/run/u/venom-echo/work.sock",
        },
        .{
            &[_:null]?[*:0]const u8{ "VENOM_ECHO_SERVER=", "XDG_RUNTIME_DIR=/run/u" },
            "/run/u/venom-echo/venom-echo.sock",
        },
        .{
            &[_:null]?[*:0]const u8{ "VENOM_ECHO_SERVER=work", "VENOM_ECHO_SOCKET=/override.sock" },
            "/override.sock",
        },
    };
    inline for (cases) |case| {
        const environ: std.process.Environ = .{ .block = .{ .slice = case[0] } };
        const p = try socketPath(a, "venom-echo", .{ .environ = environ, .uid = 42 });
        defer a.free(p);
        try std.testing.expectEqualStrings(case[1], p);
        const flag = try socketPath(
            a,
            "venom-echo",
            .{ .socket = "/flag.sock", .environ = environ, .uid = 42 },
        );
        defer a.free(flag);
        try std.testing.expectEqualStrings("/flag.sock", flag);
    }
}

test "server names" {
    for ([_][]const u8{ "work", "venom-echo", "A_1", "0", &@as([64]u8, @splat('x')) }) |name|
        try std.testing.expect(validServer(name));
    for ([_][]const u8{ "", "-x", "a.b", "a/b", "..", "a b", "é", &@as([65]u8, @splat('x')) }) |name|
        try std.testing.expect(!validServer(name));
    const environ: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{"VENOM_ECHO_SERVER=../x"} },
    };
    try std.testing.expectError(
        error.InvalidServer,
        socketPath(std.testing.allocator, "venom-echo", .{ .environ = environ, .uid = 0 }),
    );
}

test "xdg: env bases win, HOME fallbacks otherwise" {
    const a = std.testing.allocator;
    const set: std.process.Environ = .{
        .block = .{
            .slice = &[_:null]?[*:0]const u8{
                "HOME=/home/u",
                "XDG_CONFIG_HOME=/cfg/",
                "XDG_DATA_HOME=/data",
                "XDG_STATE_HOME=/st",
                "XDG_CACHE_HOME=/c",
                "XDG_RUNTIME_DIR=/run/u",
            },
        },
    };

    const unset: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{"HOME=/home/u/"} },
    };

    const cases = .{
        .{ Kind.config, "/cfg/venom-echo", "/home/u/.config/venom-echo" },
        .{ Kind.data, "/data/venom-echo", "/home/u/.local/share/venom-echo" },
        .{ Kind.state, "/st/venom-echo", "/home/u/.local/state/venom-echo" },
        .{ Kind.cache, "/c/venom-echo", "/home/u/.cache/venom-echo" },
        .{ Kind.runtime, "/run/u/venom-echo", "/tmp/venom-echo-7" },
    };

    inline for (cases) |case| {
        const with = try toolPath(a, case[0], "venom-echo", null, .{ .environ = set, .uid = 7 });
        defer a.free(with);
        try std.testing.expectEqualStrings(case[1], with);
        const without = try toolPath(
            a,
            case[0],
            "venom-echo",
            null,
            .{ .environ = unset, .uid = 7 },
        );
        defer a.free(without);
        try std.testing.expectEqualStrings(case[2], without);
    }
}

test "xdg: empty or relative variables are ignored; home override and errors" {
    const a = std.testing.allocator;
    const rel: std.process.Environ = .{
        .block = .{
            .slice = &[_:null]?[*:0]const u8{
                "HOME=/h",
                "XDG_STATE_HOME=relative/dir",
                "XDG_CONFIG_HOME=",
            },
        },
    };
    const st = try toolPath(a, .state, "venom", null, .{ .environ = rel, .uid = 0 });
    defer a.free(st);
    try std.testing.expectEqualStrings("/h/.local/state/venom", st);
    const cfg = try base(a, .config, .{ .environ = rel, .home = "/pw", .uid = 0 });
    defer a.free(cfg);
    try std.testing.expectEqualStrings("/pw/.config", cfg);
    const relhome: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{"HOME=rel"} },
    };
    try std.testing.expectError(error.NoHome, base(a, .data, .{ .uid = 0 }));
    try std.testing.expectError(error.NoHome, base(a, .data, .{ .environ = relhome, .uid = 0 }));
    try std.testing.expectError(
        error.InvalidTool,
        toolPath(a, .data, "Bad", null, .{ .home = "/h", .uid = 0 }),
    );
}

test "envKey and validTool" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("VENOM_ECHO_PANE", try envKey(&buf, "venom-echo", "_PANE"));
    try std.testing.expectError(error.InvalidTool, envKey(&buf, "venom-echo", "_SOCKET"));
    inline for (.{ "a", "venom-echo", "a0123456789-abcdefghijklmnopqrst" }) |good|
        try std.testing.expect(validTool(good));
    inline for (.{ "", "9a", "-a", "Venom", "a_b", "a0123456789-abcdefghijklmnopqrstu" }) |bad|
        try std.testing.expect(!validTool(bad));
}

test "xdg: file paths inside tool dirs" {
    const a = std.testing.allocator;
    const e: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{ "HOME=/h", "XDG_RUNTIME_DIR=/run/u" } },
    };
    const log = try toolPath(a, .state, "venom-echo", "audit.ndjson", .{ .environ = e, .uid = 0 });
    defer a.free(log);
    try std.testing.expectEqualStrings("/h/.local/state/venom-echo/audit.ndjson", log);
    const status = try toolPath(a, .runtime, "venom-echo", "x.json", .{ .environ = e, .uid = 0 });
    defer a.free(status);
    try std.testing.expectEqualStrings("/run/u/venom-echo/x.json", status);
    inline for (.{ "", ".", "..", "a/b" }) |bad|
        try std.testing.expectError(
            error.InvalidName,
            toolPath(a, .state, "venom", bad, .{ .environ = e, .uid = 0 }),
        );
}

test "xdg: config dirs follow XDG_CONFIG_DIRS, else /etc/xdg" {
    const a = std.testing.allocator;
    const e: std.process.Environ = .{
        .block = .{
            .slice = &[_:null]?[*:0]const u8{"XDG_CONFIG_DIRS=/opt/xdg/:relative::/etc/xdg"},
        },
    };
    const paths = try configDirs(a, "venomx", "defaults.json", .{ .environ = e, .uid = 0 });
    defer freePaths(a, paths);
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/opt/xdg/venomx/defaults.json", paths[0]);
    try std.testing.expectEqualStrings("/etc/xdg/venomx/defaults.json", paths[1]);
    for ([_][]const ?[*:0]const u8{ &.{}, &.{"XDG_CONFIG_DIRS="} }) |vars| {
        var block: [2:null]?[*:0]const u8 = .{ null, null };
        for (vars, 0..) |v, i| block[i] = v;
        const environ: std.process.Environ = .{ .block = .{ .slice = block[0..vars.len :null] } };
        const fallback = try configDirs(a, "venomx", null, .{ .environ = environ, .uid = 0 });
        defer freePaths(a, fallback);
        try std.testing.expectEqual(@as(usize, 1), fallback.len);
        try std.testing.expectEqualStrings("/etc/xdg/venomx", fallback[0]);
    }
    try std.testing.expectError(
        error.InvalidTool,
        configDirs(a, "../x", null, .{ .environ = e, .uid = 0 }),
    );
}

test "xdg: data dirs are the data home, then XDG_DATA_DIRS" {
    const a = std.testing.allocator;
    const e: std.process.Environ = .{
        .block = .{
            .slice = &[_:null]?[*:0]const u8{
                "HOME=/h",
                "XDG_DATA_DIRS=/opt/share/:relative::/usr/share",
            },
        },
    };
    const paths = try dataDirs(a, "applications", .{ .environ = e, .uid = 0 });
    defer freePaths(a, paths);
    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("/h/.local/share/applications", paths[0]);
    try std.testing.expectEqualStrings("/opt/share/applications", paths[1]);
    try std.testing.expectEqualStrings("/usr/share/applications", paths[2]);

    const with_home: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{ "XDG_DATA_HOME=/data", "XDG_DATA_DIRS=" } },
    };
    const defaults = try dataDirs(a, null, .{ .environ = with_home, .uid = 0 });
    defer freePaths(a, defaults);
    try std.testing.expectEqual(@as(usize, 3), defaults.len);
    try std.testing.expectEqualStrings("/data", defaults[0]);
    try std.testing.expectEqualStrings("/usr/local/share", defaults[1]);
    try std.testing.expectEqualStrings("/usr/share", defaults[2]);

    // No home and no data home: only the system directories.
    const none = try dataDirs(a, "icons", .{ .uid = 0 });
    defer freePaths(a, none);
    try std.testing.expectEqual(@as(usize, 2), none.len);
    try std.testing.expectEqualStrings("/usr/local/share/icons", none[0]);
    try std.testing.expectError(error.InvalidName, dataDirs(a, "a/b", .{ .uid = 0 }));
}
