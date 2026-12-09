const std = @import("std");
const t = std.testing;
const screens = @import("screens.zig");
const Look = screens.Look;

const venom = screens.Palette.ansi16(.{ .index = 1 });
const fancy: Look = .{ .tty = true, .palette = venom };
const no_color: Look = .{ .tty = true };
const piped: Look = .{ .tty = false };

/// Output with every SGR escape removed: the layout a snapshot checks.
fn strip(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            while (i < text.len and text[i] != 'm') i += 1;
            i += 1;
            continue;
        }
        buf[n] = text[i];
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

const sample: screens.Version = .{
    .name = "venom",
    .version = "0.0.0-dev",
    .description = "orchestrator of AI coding agents",
    .branch = "develop",
    .commit = "a315d66",
    .date = "2026-12-05",
    .zig = "0.17.1",
    .os = "linux",
    .arch = "x86_64",
    .line = "venomx 0.3.0 · protocol 1",
};

/// The plain fang beside `lines`. Screens that open with it compare against
/// this, so the drawing itself is pinned once, in "plain fang matches the
/// brand drawing".
fn fang(buf: []u8, lines: []const []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try screens.fang.write(&w, null, lines);
    return w.buffered();
}

/// `text` starts with the plain fang beside `lines`; returns what follows it.
fn afterFang(text: []const u8, lines: []const []const u8) ![]const u8 {
    var buf: [1024]u8 = undefined;
    const head = try fang(&buf, lines);
    try t.expectEqualStrings(head, text[0..@min(head.len, text.len)]);
    return text[head.len..];
}

test "Look: colour and fang only on a terminal without NO_COLOR" {
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try t.expect(Look.detect(&env, true, venom).palette != null);
    try t.expect(Look.detect(&env, false, venom).palette == null);
    try env.put("NO_COLOR", "");
    try t.expect(Look.detect(&env, true, venom).palette != null);
    try env.put("NO_COLOR", "1");
    const l = Look.detect(&env, true, venom);
    try t.expect(l.palette == null and l.tty);
}

test "plain fang matches the brand drawing" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.fang.write(&w, null, &.{ "venomx 1.0", "terminal multiplexer" });
    try t.expectEqualStrings(
        "━━━━━━  ━━━━━━\n" ++
            " ━━━━━  ━━━━━    venomx 1.0\n" ++
            "  ━━━━  ━━━━     terminal multiplexer\n" ++
            "   ━━━  ━━━\n" ++
            "    ━━  ━━\n" ++
            "      ●\n",
        w.buffered(),
    );
}

test "coloured fang: scanlines in ansi-7, the drop in the signal colour" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.fang.write(&w, venom, &.{});
    try t.expect(std.mem.startsWith(u8, w.buffered(), "\x1b[37m━\x1b[0m"));
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\x1b[31m●\x1b[0m") != null);
    var w2: std.Io.Writer = .fixed(&buf);
    try screens.fang.write(&w2, screens.Palette.ansi16(.{ .index = 11 }), &.{});
    try t.expect(std.mem.indexOf(u8, w2.buffered(), "\x1b[93m●\x1b[0m") != null);
    var w3: std.Io.Writer = .fixed(&buf);
    try screens.fang.write(&w3, .{ .signal = .{ .rgb = .{ 252, 48, 46 } } }, &.{});
    try t.expect(std.mem.indexOf(u8, w3.buffered(), "\x1b[38;2;252;48;46m●") != null);
}

test "--version on a terminal: the fang and five lines" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeVersion(&w, fancy, sample, .auto);
    try t.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x1b) != null);
    var plain: [2048]u8 = undefined;
    const rest = try afterFang(strip(&plain, w.buffered()), &.{
        "venom 0.0.0-dev",
        "orchestrator of AI coding agents",
        "develop a315d66 · 2026-12-05",
        "zig 0.17.1 · linux x86_64",
        "venomx 0.3.0 · protocol 1",
    });
    try t.expectEqualStrings("", rest);
}

test "--version with NO_COLOR: the lines without fang or colour" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var v = sample;
    v.line = null;
    v.branch = null;
    try screens.writeVersion(&w, no_color, v, .auto);
    try t.expectEqualStrings(
        "venom 0.0.0-dev\n" ++
            "orchestrator of AI coding agents\n" ++
            "a315d66 · 2026-12-05\n" ++
            "zig 0.17.1 · linux x86_64\n",
        w.buffered(),
    );
}

test "--version piped: one line; --short: the version alone" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeVersion(&w, piped, sample, .auto);
    try screens.writeVersion(&w, fancy, sample, .short);
    var v = sample;
    v.commit = null;
    try screens.writeVersion(&w, piped, v, .auto);
    try t.expectEqualStrings(
        "venom 0.0.0-dev (a315d66)\n0.0.0-dev\nvenom 0.0.0-dev\n",
        w.buffered(),
    );
}

test "--version --json: fields plus product fields, no decoration" {
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(t.allocator);
    try obj.put(t.allocator, "venomx", .{ .bool = true });
    var v = sample;
    v.json = .{ .object = obj };
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeVersion(&w, fancy, v, .json);
    try t.expectEqualStrings(
        "{\"name\":\"venom\",\"version\":\"0.0.0-dev\",\"description\":\"orchestrator of AI " ++
            "coding agents\",\"branch\":\"develop\",\"commit\":\"a315d66\"," ++
            "\"date\":\"2026-12-05\",\"zig\":\"0.17.1\",\"target\":\"x86_64-linux\"," ++
            "\"venomx\":true}\n",
        w.buffered(),
    );
}

const sections = [_]screens.Section{
    .{ .title = "DAEMON", .prefixes = &.{ "runtime", "daemon" } },
    .{ .title = "CONFIG", .prefixes = &.{"config"} },
    .{ .title = "GRANTS", .prefixes = &.{"grants"} },
    .{ .title = "HARNESSES", .prefixes = &.{"harness"} },
};

const items = [_]screens.Item{
    .{
        .id = "runtime.socket_path",
        .status = .ok,
        .message = "socket path /home/u/.run/venom.sock fits",
        .fix = "ls -l /home/u/.run",
    },
    .{ .id = "daemon.up", .status = .ok, .message = "running", .fix = "venom doctor" },
    .{
        .id = "config.file",
        .status = .warn,
        .message = "unknown key in /home/u/.config/venom/config.zon",
        .why = "it is ignored",
        .fix = "venom config check",
    },
    .{
        .id = "grants.audit",
        .status = .fail,
        .message = "audit log is not writable",
        .fix = "mkdir -p ~/.local/state/venom\nvenom doctor",
    },
    .{
        .id = "harness.claude",
        .status = .ok,
        .message = "claude 2.1 on PATH",
        .fix = "claude --version",
    },
    .{ .id = "harness.opencode", .status = .skip, .message = "opencode not on PATH" },
    .{
        .id = "schema.digest",
        .status = .ok,
        .message = "CLI and daemon schemas match",
        .fix = "venom doctor --json",
    },
};

const view: screens.DoctorView = .{
    .name = "venom",
    .version = "0.0.0-dev",
    .description = "orchestrator of AI coding agents",
    .sections = &sections,
    .items = &items,
    .home = "/home/u",
    .width = 40,
};

test "doctor on a terminal: fang header, folded ok sections, details for warn and fail" {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeDoctor(&w, fancy, view);
    var plain: [8192]u8 = undefined;
    const rest = try afterFang(
        strip(&plain, w.buffered()),
        &.{ "venom 0.0.0-dev doctor", "orchestrator of AI coding agents" },
    );
    try t.expectEqualStrings(
        "\n" ++
            "DAEMON                              2 ok\n" ++
            "CONFIG                         1 warning\n" ++
            "  ▲ config.file\n" ++
            "    what  unknown key in ~/.config/venom/config.zon\n" ++
            "    why   it is ignored\n" ++
            "    fix   venom config check\n" ++
            "GRANTS                         1 failure\n" ++
            "  ✕ grants.audit\n" ++
            "    what  audit log is not writable\n" ++
            "    fix   mkdir -p ~/.local/state/venom\n" ++
            "    fix   venom doctor\n" ++
            "HARNESSES              1 ok · 1 optional\n" ++
            "OTHER                               1 ok\n" ++
            "\n" ++
            "4 ok · 1 warning · 1 failure · 1 optional · exit 1 · --verbose shows every check · " ++
            "--json for scripts\n",
        rest,
    );

    try t.expectEqual(@as(u8, 1), screens.exitCode(&items));
    try t.expectEqual(@as(u8, 0), screens.exitCode(items[0..3]));
}

test "doctor piped, verbose: no fang or colour, every check, faint optional" {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var v = view;
    v.verbose = true;
    v.items = &.{ items[0], items[2], items[5] };
    try screens.writeDoctor(&w, piped, v);
    try t.expectEqualStrings(
        "venom 0.0.0-dev doctor\n" ++
            "\n" ++
            "DAEMON                              1 ok\n" ++
            "  ● runtime.socket_path  socket path ~/.run/venom.sock fits\n" ++
            "CONFIG                         1 warning\n" ++
            "  ▲ config.file\n" ++
            "    what  unknown key in ~/.config/venom/config.zon\n" ++
            "    why   it is ignored\n" ++
            "    fix   venom config check\n" ++
            "HARNESSES                     1 optional\n" ++
            "  ○ opencode not on PATH · optional\n" ++
            "\n" ++
            "1 ok · 1 warning · 1 optional · exit 0 · --json for scripts\n",
        w.buffered(),
    );
}

test "doctor --json keeps real paths and round-trips through parseDoctor" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeDoctorJson(&w, items[2..4]);
    try t.expectEqualStrings(
        "{\"status\":1,\"checks\":[{\"id\":\"config.file\",\"status\":\"warn\"," ++
            "\"message\":\"unknown key in /home/u/.config/venom/config.zon\",\"why\":\"it is " ++
            "ignored\",\"fix\":\"venom config check\"}," ++
            "{\"id\":\"grants.audit\",\"status\":\"fail\",\"message\":\"audit log is not " ++
            "writable\",\"fix\":\"mkdir -p ~/.local/state/venom\\nvenom doctor\"}]}\n",
        w.buffered(),
    );
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        w.buffered(),
        .{},
    );
    const back = try screens.parseDoctor(arena.allocator(), parsed);
    try t.expectEqual(@as(usize, 2), back.len);
    try t.expectEqual(screens.Mark.fail, back[1].status);
    try t.expectEqualStrings("it is ignored", back[0].why.?);
    try t.expect(back[1].why == null);
}

test "writeTilde replaces only whole home prefixes" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeTilde(&w, "/home/u", "/home/u/a, /home/user/b, '/home/u' x/home/u/c");
    try t.expectEqualStrings("~/a, /home/user/b, '~' x/home/u/c", w.buffered());
}

// ---------------------------------------------------------------- --help

const cli = @import("root.zig");
const testing = @import("testing.zig");

const Sample = cli.WithBootstrap(cli.manifest.normalize(.{
    .format = 1,
    .tool = "venom",
    .summary = "orchestrator for coding agents",
    .start_here = .{
        .{ .command = "", .summary = "start everything, attach to home" },
        .{
            .command = "lane new <name>",
            .summary = "a lane for a folder: its session, agents, tasks",
        },
        .{ .command = "agent new" },
        .{ .command = "doctor", .summary = "check the install, daemons and harnesses" },
    },
    .help_hidden = .{ "widget", "agent set-tags" },
    .verbs = .{
        .{
            .name = "agent.new",
            .summary = "start Claude Code or Codex in the lane",
            .result = .{ .kind = .null },
            .grant = .spawn,
        },
        .{
            .name = "agent.list",
            .summary = "List agents",
            .result = .{ .kind = .null },
            .grant = .read,
        },
        .{
            .name = "agent.set_tags",
            .summary = "Tag an agent",
            .result = .{ .kind = .null },
            .grant = .write,
        },
        .{
            .name = "lane.show",
            .summary = "Show a lane",
            .result = .{ .kind = .null },
            .grant = .read,
        },
        .{
            .name = "widget.place",
            .summary = "Place a widget",
            .result = .{ .kind = .null },
            .grant = .write,
        },
        .{
            .name = "events",
            .summary = "the event log, --follow. Streams until cancelled, one item per line.",
            .result = .{ .kind = .null },
            .grant = .read,
        },
    },
}), &.{}, .{ .local = .{
    .{
        .name = "lane.new",
        .summary = "Create a lane",
        .result = .{ .kind = .object, .fields = .{} },
    },
} });

const sample_help =
    "\n" ++
    "USAGE\n" ++
    "  venom                         start everything, attach to home\n" ++
    "  venom <group> <command>       e.g. venom lane new <name>\n" ++
    "\n" ++
    "START HERE\n" ++
    "  venom lane new <name>         a lane for a folder: its session, agents, tasks\n" ++
    "  venom agent new               start Claude Code or Codex in the lane\n" ++
    "  venom doctor                  check the install, daemons and harnesses\n" ++
    "\n" ++
    "GROUPS\n" ++
    "  agent   list new\n" ++
    "  events  the event log, --follow\n" ++
    "  lane    new show\n" ++
    "\n" ++
    "EVERY COMMAND\n" ++
    "  --json  machine output · --help  its flags · venom skill  the guide for agents\n" ++
    "\n" ++
    "venom <group> --help lists flags, grants and examples\n";

test "--help on a terminal: the fang, then the map from the schema" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try Sample.writeHelp(arena.allocator(), &w, fancy, "0.0.0-dev", "");
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\x1b[90mUSAGE\x1b[0m") != null);
    var plain: [8192]u8 = undefined;
    const rest = try afterFang(
        strip(&plain, w.buffered()),
        &.{ "venom 0.0.0-dev", "orchestrator for coding agents" },
    );
    try t.expectEqualStrings(sample_help, rest);
}

test "--help piped: no fang or colour; a group or command lists its flags" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try Sample.writeHelp(arena.allocator(), &w, piped, "0.0.0-dev", "");
    try t.expectEqualStrings(
        "venom 0.0.0-dev\norchestrator for coding agents\n" ++ sample_help,
        w.buffered(),
    );
    try t.expectEqualStrings("venom", Sample.schema.tool);
    try t.expectEqual(@as(usize, 4), Sample.schema.start_here.len);

    var g: std.Io.Writer = .fixed(&buf);
    try Sample.writeHelp(arena.allocator(), &g, piped, "0.0.0-dev", "agent");
    try t.expect(
        std.mem.indexOf(
            u8,
            g.buffered(),
            "agent set-tags  Tag an agent\n  wire: agent.set_tags; grant: write",
        ) != null,
    );
    try t.expect(std.mem.indexOf(u8, g.buffered(), "lane show") == null);
}

// ---------------------------------------------------------------- errors

test "error with details: labelled lines, ~ paths, faint code line" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const e: screens.ErrorView = .{
        .title = "venom could not start venomx",
        .code = "denied.insecure_path",
        .what = "the socket folder is not private",
        .path = "/home/u/.cache/venom-rt/venom",
        .why = "venomx only listens in a folder that is yours with mode 0700,\nso no other user " ++
            "can drive your panes",
        .fix = "chmod 700 /home/u/.cache/venom-rt/venom",
        .next = "venom doctor checks the rest",
        .home = "/home/u",
    };

    try screens.writeError(&w, fancy, e);
    try t.expect(
        std.mem.startsWith(
            u8,
            w.buffered(),
            "\x1b[1m\x1b[31m✕ venom could not start venomx\x1b[0m",
        ),
    );

    var plain: [4096]u8 = undefined;
    const want =
        "✕ venom could not start venomx\n" ++
        "\n" ++
        "  what  the socket folder is not private\n" ++
        "  path  ~/.cache/venom-rt/venom\n" ++
        "  why   venomx only listens in a folder that is yours with mode 0700,\n" ++
        "        so no other user can drive your panes\n" ++
        "  fix   chmod 700 ~/.cache/venom-rt/venom\n" ++
        "\n" ++
        "  code denied.insecure_path · exit 4 · venom doctor checks the rest\n";

    try t.expectEqualStrings(want, strip(&plain, w.buffered()));
    var p: std.Io.Writer = .fixed(&buf);
    try screens.writeError(&p, piped, e);
    try t.expectEqualStrings(want, p.buffered());
}

test "error with a log tail: last three lines, alternatives joined with or" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeError(&w, fancy, .{
        .title = "venom could not start its daemon",
        .code = "unavailable.startup_deadline",
        .what = "the daemon did not get ready within 5 s",
        .log = "/home/u/.local/state/venom/venom.log  (last 3 lines)",
        .log_lines = &.{
            "13:16:01 starting",
            "13:16:02 opening event log",
            "13:16:02 replaying 36 commits",
            "13:16:07 error: lock held by pid 4122 (venom serve)",
        },
        .fix = "kill 4122\nvenom doctor",
        .home = "/home/u",
    });

    try t.expect(std.mem.indexOf(u8, w.buffered(), "\x1b[31m13:16:07 error") != null);
    var plain: [4096]u8 = undefined;
    try t.expectEqualStrings(
        "✕ venom could not start its daemon\n" ++
            "\n" ++
            "  what  the daemon did not get ready within 5 s\n" ++
            "  log   ~/.local/state/venom/venom.log  (last 3 lines)\n" ++
            "        13:16:02 opening event log\n" ++
            "        13:16:02 replaying 36 commits\n" ++
            "        13:16:07 error: lock held by pid 4122 (venom serve)\n" ++
            "  fix   kill 4122   or   venom doctor\n" ++
            "\n" ++
            "  code unavailable.startup_deadline · exit 6\n",
        strip(&plain, w.buffered()),
    );
}

test "simple error: one line plus the code line; unknown command is invalid_params" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try screens.writeError(
        &w,
        piped,
        .{
            .title = "root does not exist: /home/u/src/nope",
            .command = "lane new",
            .code = "invalid_params.root",
            .home = "/home/u",
        },
    );

    try screens.writeError(
        &w,
        piped,
        .{
            .title = "unknown command agnet",
            .code = "invalid_params.usage",
            .next = "venom --help lists the groups",
        },
    );

    try t.expectEqualStrings(
        "✕ lane new: root does not exist: ~/src/nope\n" ++
            "  code invalid_params.root · exit 2\n" ++
            "✕ unknown command agnet\n" ++
            "  code invalid_params.usage · exit 2 · venom --help lists the groups\n",
        w.buffered(),
    );

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const call = try Sample.parse(arena.allocator(), &.{ "agnet", "list" });
    try t.expectEqual(@as(u8, 2), screens.errorExit(call.failure.?.code));
}

test "run with a look: the map for --help, a ✕ error for an unknown command" {
    const Tiny = testing.Generator(
        .{ .format = 1, .tool = "tiny", .summary = "a tiny tool", .verbs = .{
            .{
                .name = "pane.list",
                .summary = "List panes",
                .result = .{ .kind = .null },
                .grant = .read,
            },
        } },
    );

    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err: std.Io.Writer = .fixed(&err_buf);
    try t.expectEqual(
        @as(u8, 0),
        try Tiny.run(
            t.allocator,
            &.{"--help"},
            .{ .stdout = &out, .stderr = &err, .look = piped, .version = "1.0" },
        ),
    );

    try t.expect(std.mem.startsWith(u8, out.buffered(), "tiny 1.0\na tiny tool\n\nUSAGE\n"));
    try t.expect(std.mem.indexOf(u8, out.buffered(), "  pane  list\n") != null);
    try t.expectEqual(
        @as(u8, 2),
        try Tiny.run(
            t.allocator,
            &.{ "pnae", "list" },
            .{ .stdout = &out, .stderr = &err, .look = piped },
        ),
    );

    try t.expectEqualStrings(
        "✕ unknown command: pnae\n  code invalid_params.usage · exit 2 · tiny --help lists the " ++
            "groups\n",
        err.buffered(),
    );
}
