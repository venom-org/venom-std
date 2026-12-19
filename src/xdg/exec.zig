//! exec: turns the `Exec` value of a desktop entry into an argument vector.
//!
//! The result is argv only: nothing here builds a shell string, and no
//! expansion other than the field codes below ever happens. The input is the
//! value after string unescaping (what `DesktopEntry.exec` holds); this file
//! applies the second layer, the `Exec` quoting rules:
//!
//! - Arguments are separated by spaces and tabs.
//! - An argument with reserved characters is enclosed in double quotes. Inside
//!   quotes, `"`, `` ` ``, `$` and `\` must each be preceded by a backslash.
//!   (In the file the backslash is itself escaped, so `\\` there becomes one
//!   backslash here and `\\\\` two.)
//! - Outside quotes the reserved characters (space, tab, newline, `"`, `'`,
//!   `\`, `>`, `<`, `~`, `|`, `&`, `;`, `$`, `*`, `?`, `#`, `(`, `)`, `` ` ``)
//!   are not allowed; nothing may follow a closing quote but a separator.
//!
//! Field codes:
//!
//! | Code | Becomes |
//! |------|---------|
//! | `%f`, `%u` | the first of `Context.files` / `Context.urls`, or nothing |
//! | `%F`, `%U` | every file / URL, as separate arguments; only as a whole argument |
//! | `%i` | `--icon` and the icon name, or nothing; only as a whole argument |
//! | `%c` | the translated name |
//! | `%k` | the path of the desktop file |
//! | `%%` | a literal `%` |
//! | `%d %D %n %N %v %m` | nothing (deprecated) |
//!
//! An argument made only of codes that became nothing is dropped. Any other
//! code, a trailing `%`, a malformed quote or an empty command is an error.

const std = @import("std");

pub const Error = error{
    InvalidQuoting,
    InvalidFieldCode,
    /// `Exec` is over `max_exec` bytes or has over `max_template_args` arguments.
    TooLong,
    /// The command has no arguments, or a value passed in holds a NUL byte.
    EmptyCommand,
    InvalidArgument,
    OutOfMemory,
};

pub const max_exec = 8192;
pub const max_template_args = 256;

/// What the field codes expand to. All values are supplied by the caller.
pub const Context = struct {
    files: []const []const u8 = &.{},
    urls: []const []const u8 = &.{},
    /// The `Icon` value, for `%i`.
    icon: ?[]const u8 = null,
    /// The translated `Name`, for `%c`.
    name: ?[]const u8 = null,
    /// The path of the desktop file, for `%k`.
    desktop_file: ?[]const u8 = null,
};

pub fn freeArgv(gpa: std.mem.Allocator, args: []const []u8) void {
    for (args) |a| gpa.free(a);
    gpa.free(args);
}

/// The argument vector for `exec`; `argv[0]` is the program. Free with `freeArgv`.
pub fn argv(gpa: std.mem.Allocator, exec: []const u8, ctx: Context) Error![][]u8 {
    if (exec.len > max_exec) return error.TooLong;
    for ([_][]const []const u8{ ctx.files, ctx.urls }) |list| for (list) |s| try checkValue(s);
    for ([_]?[]const u8{ ctx.icon, ctx.name, ctx.desktop_file }) |s| try checkValue(s orelse "");
    if (std.mem.indexOfScalar(u8, exec, 0) != null) return error.InvalidArgument;

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |a| gpa.free(a);
        out.deinit(gpa);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(gpa);

    var template_args: usize = 0;
    var i: usize = 0;
    while (true) {
        while (i < exec.len and (exec[i] == ' ' or exec[i] == '\t')) i += 1;
        if (i >= exec.len) break;
        template_args += 1;
        if (template_args > max_template_args) return error.TooLong;
        cur.clearRetainingCapacity();
        const arg = try scanArg(exec, &i, &cur, gpa);
        try expand(gpa, &out, &cur, arg, ctx);
    }
    if (out.items.len == 0) return error.EmptyCommand;
    return out.toOwnedSlice(gpa);
}

/// One scanned argument: its text with field codes kept as the two-byte
/// marker (0x01, code) so a literal `%` in quotes stays distinguishable.
const Scanned = struct {
    /// The argument is exactly one `%F`, `%U` or `%i` and nothing else.
    sole: ?u8 = null,
    /// Some byte of the argument is not a field code.
    has_literal: bool = false,
};

fn checkValue(s: []const u8) Error!void {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidArgument;
}

const marker = 0x01;

fn scanArg(exec: []const u8, i: *usize, cur: *std.ArrayList(u8), gpa: std.mem.Allocator) Error!Scanned {
    var s: Scanned = .{};
    var quoted = false;
    var codes: usize = 0;
    var last_code: u8 = 0;
    if (exec[i.*] == '"') {
        quoted = true;
        i.* += 1;
        s.has_literal = true;
    }
    while (true) {
        if (i.* >= exec.len) {
            if (quoted) return error.InvalidQuoting;
            break;
        }
        const ch = exec[i.*];
        if (quoted) {
            if (ch == '"') {
                i.* += 1;
                if (i.* < exec.len and exec[i.*] != ' ' and exec[i.*] != '\t') return error.InvalidQuoting;
                break;
            }
            if (ch == '`' or ch == '$') return error.InvalidQuoting;
            if (ch == '\\') {
                i.* += 1;
                if (i.* >= exec.len) return error.InvalidQuoting;
                switch (exec[i.*]) {
                    '"', '`', '$', '\\' => {},
                    else => return error.InvalidQuoting,
                }
                try cur.append(gpa, exec[i.*]);
                i.* += 1;
                continue;
            }
        } else {
            if (ch == ' ' or ch == '\t') break;
            if (std.mem.indexOfScalar(u8, "\n\"'\\><~|&;$*?#()`", ch) != null) return error.InvalidQuoting;
        }
        if (ch == '%') {
            i.* += 1;
            if (i.* >= exec.len) return error.InvalidFieldCode;
            const code = exec[i.*];
            i.* += 1;
            if (code == '%') {
                try cur.append(gpa, '%');
                s.has_literal = true;
                continue;
            }
            switch (code) {
                'f', 'F', 'u', 'U', 'i', 'c', 'k', 'd', 'D', 'n', 'N', 'v', 'm' => {},
                else => return error.InvalidFieldCode,
            }
            try cur.appendSlice(gpa, &.{ marker, code });
            codes += 1;
            last_code = code;
            continue;
        }
        // Control bytes other than tab never reach here with the marker value.
        if (ch == marker) return error.InvalidArgument;
        try cur.append(gpa, ch);
        s.has_literal = true;
        i.* += 1;
    }
    if (codes == 1 and !s.has_literal and cur.items.len == 2 and !quoted) s.sole = last_code;
    return s;
}

fn expand(
    gpa: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    cur: *std.ArrayList(u8),
    s: Scanned,
    ctx: Context,
) Error!void {
    if (s.sole) |code| switch (code) {
        'F', 'U' => {
            const list = if (code == 'F') ctx.files else ctx.urls;
            try out.ensureUnusedCapacity(gpa, list.len);
            for (list) |item| out.appendAssumeCapacity(try gpa.dupe(u8, item));
            return;
        },
        'i' => {
            if (ctx.icon) |icon| if (icon.len > 0) {
                try out.ensureUnusedCapacity(gpa, 2);
                out.appendAssumeCapacity(try gpa.dupe(u8, "--icon"));
                out.appendAssumeCapacity(try gpa.dupe(u8, icon));
            };
            return;
        },
        else => {},
    };

    var arg: std.ArrayList(u8) = .empty;
    errdefer arg.deinit(gpa);
    var i: usize = 0;
    while (i < cur.items.len) : (i += 1) {
        if (cur.items[i] != marker) {
            try arg.append(gpa, cur.items[i]);
            continue;
        }
        i += 1;
        const code = cur.items[i];
        const text: []const u8 = switch (code) {
            'f' => if (ctx.files.len > 0) ctx.files[0] else "",
            'u' => if (ctx.urls.len > 0) ctx.urls[0] else "",
            'c' => ctx.name orelse "",
            'k' => ctx.desktop_file orelse "",
            'F', 'U', 'i' => return error.InvalidFieldCode,
            else => "",
        };
        try arg.appendSlice(gpa, text);
    }
    if (arg.items.len == 0 and !s.has_literal) {
        arg.deinit(gpa);
        return;
    }
    try out.ensureUnusedCapacity(gpa, 1);
    out.appendAssumeCapacity(try arg.toOwnedSlice(gpa));
}

// --- tests ---

const t = std.testing;

fn expectArgv(exec: []const u8, ctx: Context, want: []const []const u8) !void {
    const got = try argv(t.allocator, exec, ctx);
    defer freeArgv(t.allocator, got);
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
}

test "exec: plain arguments and separators" {
    try expectArgv("app", .{}, &.{"app"});
    try expectArgv("  env  FOO=bar\tapp -x  ", .{}, &.{ "env", "FOO=bar", "app", "-x" });
}

test "exec: quoting rules" {
    try expectArgv("sh -c \"echo a b\"", .{}, &.{ "sh", "-c", "echo a b" });
    try expectArgv("app \"a\\\"b\" \"\\`\\$\\\\\"", .{}, &.{ "app", "a\"b", "`$\\" });
    try expectArgv("app \"\"", .{}, &.{ "app", "" });
    try expectArgv("app \"%%\"", .{}, &.{ "app", "%" });
    const bad = [_][]const u8{
        "app \"unterminated",
        "app \"a\\x\"",
        "app \"a$b\"",
        "app \"a`b\"",
        "app \"a\"b",
        "app a;b",
        "app a'b",
        "app a\\b",
        "app $HOME",
        "app a|b",
        "app \"trailing\\",
    };
    for (bad) |b| try t.expectError(error.InvalidQuoting, argv(t.allocator, b, .{}));
}

test "exec: field codes" {
    const ctx: Context = .{
        .files = &.{ "/a b", "/c" },
        .urls = &.{"https://x/y"},
        .icon = "ico",
        .name = "Name",
        .desktop_file = "/d/app.desktop",
    };
    try expectArgv("app %f", ctx, &.{ "app", "/a b" });
    try expectArgv("app %F end", ctx, &.{ "app", "/a b", "/c", "end" });
    try expectArgv("app %u %U", ctx, &.{ "app", "https://x/y", "https://x/y" });
    try expectArgv("app %i", ctx, &.{ "app", "--icon", "ico" });
    try expectArgv("app --name=%c %k", ctx, &.{ "app", "--name=Name", "/d/app.desktop" });
    try expectArgv("app 100%% %d%D%n%N%v%m x", ctx, &.{ "app", "100%", "x" });
    // Nothing supplied: codes are dropped.
    try expectArgv("app %f %F %U %i %c", .{}, &.{"app"});
    try expectArgv("app --file=%f", .{}, &.{ "app", "--file=" });
    // Expanded values are never re-parsed.
    try expectArgv("app %f", .{ .files = &.{"a b; $(x) \"q\""} }, &.{ "app", "a b; $(x) \"q\"" });
    for ([_][]const u8{ "app %x", "app %", "app a%", "app x%F", "app \"%F\"", "app x%i" }) |bad|
        try t.expectError(error.InvalidFieldCode, argv(t.allocator, bad, ctx));
}

test "exec: no leaks when allocation fails" {
    const Run = struct {
        fn run(a: std.mem.Allocator) !void {
            const got = try argv(a, "app \"a b\" %F %i --n=%c", .{
                .files = &.{ "f1", "f2" },
                .icon = "ico",
                .name = "N",
            });
            freeArgv(a, got);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Run.run, .{});
}

test "exec: empty, long and hostile input" {
    try t.expectError(error.EmptyCommand, argv(t.allocator, "", .{}));
    try t.expectError(error.EmptyCommand, argv(t.allocator, "  ", .{}));
    try t.expectError(error.EmptyCommand, argv(t.allocator, "%f", .{}));
    try t.expectError(error.InvalidArgument, argv(t.allocator, "a\x00b", .{}));
    try t.expectError(error.InvalidArgument, argv(t.allocator, "a\x01b", .{}));
    try t.expectError(error.InvalidArgument, argv(t.allocator, "app %f", .{ .files = &.{"a\x00"} }));
    const long: [max_exec + 1]u8 = @splat('a');
    try t.expectError(error.TooLong, argv(t.allocator, &long, .{}));
    var many: [2 * (max_template_args + 1)]u8 = undefined;
    for (&many, 0..) |*ch, k| ch.* = if (k % 2 == 0) 'a' else ' ';
    try t.expectError(error.TooLong, argv(t.allocator, &many, .{}));
}

fn fuzzOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const n = smith.slice(&buf);
    const got = argv(t.allocator, buf[0..n], .{
        .files = &.{ "f1", "f2" },
        .urls = &.{"u"},
        .icon = "i",
        .name = "n",
        .desktop_file = "k",
    }) catch return;
    freeArgv(t.allocator, got);
}

test "exec: fuzz arbitrary bytes" {
    try t.fuzz({}, fuzzOne, .{});
}
