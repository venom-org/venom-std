//! Shared command-line screens: the fang mark, `--version` and the `doctor`
//! report, so every product looks the same in a plain terminal.
//!
//! On a terminal the fang heads each screen, its drop in the product's signal
//! colour.
//! Piped, or with a non-empty `NO_COLOR`, there is no fang and no colour.
//! `--json` never prints decoration and carries real paths; human output
//! shows paths under `$HOME` with `~`.

const std = @import("std");
const builtin = @import("builtin");
const proto = @import("proto");
const Writer = std.Io.Writer;

/// A terminal colour: the terminal's own, an ANSI palette index, or RGB.
pub const Color = union(enum) {
    default,
    index: u8,
    rgb: [3]u8,
};

/// The colours the screens use. Products with a truecolor theme fill it from
/// their theme; `ansi16` works on any colour terminal.
pub const Palette = struct {
    /// The product's signal colour: the fang's drop.
    signal: Color,
    /// The fang's scanlines.
    lines: Color = .{ .index = 7 },
    /// Captions, section counts, labels.
    muted: Color = .{ .index = 8 },
    /// Optional checks that do not apply, the summary line.
    faint: Color = .{ .index = 8 },
    ok: Color = .{ .index = 2 },
    warn: Color = .{ .index = 3 },
    fail: Color = .{ .index = 1 },

    /// The 16-colour palette with `signal` as the fang's drop.
    pub fn ansi16(signal: Color) Palette {
        return .{ .signal = signal };
    }
};

/// How a screen is drawn: on a terminal or not, and with which colours.
/// `palette` null means no colour and no fang.
pub const Look = struct {
    tty: bool,
    palette: ?Palette = null,

    /// Colour and fang only on a terminal without a non-empty `NO_COLOR`.
    pub fn detect(env: *const std.process.Environ.Map, tty: bool, palette: Palette) Look {
        if (!tty) return .{ .tty = false };
        if (env.get("NO_COLOR")) |v| if (v.len > 0) return .{ .tty = true };
        return .{ .tty = true, .palette = palette };
    }
};

// ---------------------------------------------------------------- painting

const Tone = enum { plain, bold, muted, faint };

fn sgr(w: *Writer, c: Color) !void {
    switch (c) {
        .default => try w.writeAll("\x1b[39m"),
        .index => |i| if (i < 8)
            try w.print("\x1b[{d}m", .{30 + @as(u32, i)})
        else if (i < 16)
            try w.print("\x1b[{d}m", .{90 + @as(u32, i) - 8})
        else
            try w.print("\x1b[38;5;{d}m", .{i}),
        .rgb => |v| try w.print("\x1b[38;2;{d};{d};{d}m", .{ v[0], v[1], v[2] }),
    }
}

/// Starts `color` (and bold or faint); `end` resets. No-ops without a palette.
fn begin(w: *Writer, p: ?Palette, color: ?Color, bold: bool, dim: bool) !void {
    _ = p orelse return;
    if (bold) try w.writeAll("\x1b[1m");
    if (dim) try w.writeAll("\x1b[2m");
    if (color) |c| try sgr(w, c);
}

fn end(w: *Writer, p: ?Palette) !void {
    if (p != null) try w.writeAll("\x1b[0m");
}

fn toneColor(p: Palette, tone: Tone) ?Color {
    return switch (tone) {
        .plain, .bold => null,
        .muted => p.muted,
        .faint => p.faint,
    };
}

fn painted(w: *Writer, p: ?Palette, tone: Tone, text: []const u8, home: ?[]const u8) !void {
    if (p) |pal| try begin(w, p, toneColor(pal, tone), tone == .bold, tone == .faint);
    try writeTilde(w, home, text);
    try end(w, p);
}

fn glyph(w: *Writer, p: ?Palette, color: ?Color, text: []const u8) !void {
    try begin(w, p, color, false, false);
    try w.writeAll(text);
    try end(w, p);
}

/// Writes `text` with every `home` path prefix shown as `~`. A match must end
/// at `/`, at the end of the text, or at a character that ends a path.
pub fn writeTilde(w: *Writer, home: ?[]const u8, text: []const u8) !void {
    const h = home orelse return w.writeAll(text);
    if (h.len < 2) return w.writeAll(text);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, h)) |at| {
        const after = at + h.len;
        const boundary = after == text.len or switch (text[after]) {
            '/', ' ', '\'', '"', ')', ',', ';', ':' => true,
            else => false,
        };
        const starts = at == 0 or switch (text[at - 1]) {
            ' ', '\'', '"', '(', '=', ':' => true,
            else => false,
        };
        try w.writeAll(text[i..at]);
        if (boundary and starts) try w.writeByte('~') else try w.writeAll(h);
        i = after;
    }
    try w.writeAll(text[i..]);
}

fn columns(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

// ---------------------------------------------------------------- fang

/// The fang mark: two fangs as heavy scanlines, and a drop (`●`) in the
/// signal colour.
pub const fang = struct {
    pub const rows = [_][]const u8{
        "━━━━━━  ━━━━━━",
        " ━━━━━  ━━━━━",
        "  ━━━━  ━━━━",
        "   ━━━  ━━━",
        "    ━━  ━━",
        "      ●",
    };

    /// Columns the art takes, and where a caption starts.
    pub const art_width = 14;
    pub const caption_col = 17;
    pub const height = rows.len;
    const drop = "●";

    /// The row the first caption goes beside: row 1, or row 0 when five or
    /// more captions would not fit below it.
    pub fn firstCaptionRow(n: usize) usize {
        return if (n >= rows.len - 1) 0 else 1;
    }

    /// The fang with up to six caption lines beside it. The first caption is
    /// bold, the rest muted. `palette` null prints plain text.
    pub fn write(w: *Writer, palette: ?Palette, captions: []const []const u8) !void {
        const top = firstCaptionRow(captions.len);
        for (rows, 0..) |row, y| {
            var it = (try std.unicode.Utf8View.init(row)).iterator();
            var pending: usize = 0;
            while (it.nextCodepointSlice()) |g| {
                if (g[0] == ' ') {
                    pending += 1;
                    continue;
                }
                try w.splatByteAll(' ', pending);
                pending = 0;
                const c: ?Color = if (palette) |p|
                    (if (std.mem.eql(u8, g, drop)) p.signal else p.lines)
                else
                    null;
                try glyph(w, palette, c, g);
            }
            if (y >= top and y - top < captions.len) {
                try w.splatByteAll(' ', caption_col - columns(row));
                try painted(w, palette, if (y == top) .bold else .muted, captions[y - top], null);
            }
            try w.writeByte('\n');
        }
    }
};

// ---------------------------------------------------------------- --version

/// What `--version` reports.
pub const Version = struct {
    /// Product name, e.g. `venom`.
    name: []const u8,
    version: []const u8,
    /// One line on what the product is.
    description: []const u8,
    branch: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    /// Build or commit date, e.g. `2026-12-05`.
    date: ?[]const u8 = null,
    zig: []const u8 = builtin.zig_version_string,
    os: []const u8 = @tagName(builtin.os.tag),
    arch: []const u8 = @tagName(builtin.cpu.arch),
    /// An optional product line, e.g. `venomx 0.3.0 · protocol 1`.
    line: ?[]const u8 = null,
    /// Product fields for `--json`: an object whose members are appended.
    json: ?std.json.Value = null,
};

pub const VersionMode = enum {
    /// The fang screen on a terminal, otherwise one line.
    auto,
    /// `--short`: only the version string, for scripts.
    short,
    /// `--json`.
    json,
};

/// `--version`. On a terminal with colour: the fang with the product, its
/// description, branch, commit and date, zig and target, and the product
/// line. On a terminal with `NO_COLOR`: the same lines without the fang.
/// Piped: `<name> <version> (<commit>)`. `--short`: `<version>` alone.
pub fn writeVersion(w: *Writer, look: Look, v: Version, mode: VersionMode) !void {
    switch (mode) {
        .json => return versionJson(w, v),
        .short => return w.print("{s}\n", .{v.version}),
        .auto => if (!look.tty) return versionLine(w, v),
    }

    var bufs: [3][256]u8 = undefined;
    var lines: [5][]const u8 = undefined;
    var n: usize = 0;
    lines[n] = try std.fmt.bufPrint(&bufs[0], "{s} {s}", .{ v.name, v.version });
    n += 1;
    lines[n] = v.description;
    n += 1;
    if (v.branch != null or v.commit != null or v.date != null) {
        var bw: Writer = .fixed(&bufs[1]);
        if (v.branch) |b| try bw.writeAll(b);
        if (v.commit) |c| {
            if (v.branch != null) try bw.writeByte(' ');
            try bw.writeAll(c);
        }
        if (v.date) |d| {
            if (v.branch != null or v.commit != null) try bw.writeAll(" · ");
            try bw.writeAll(d);
        }
        lines[n] = bw.buffered();
        n += 1;
    }

    lines[n] = try std.fmt.bufPrint(&bufs[2], "zig {s} · {s} {s}", .{ v.zig, v.os, v.arch });
    n += 1;
    if (v.line) |l| {
        lines[n] = l;
        n += 1;
    }

    if (look.palette) |p| return fang.write(w, p, lines[0..n]);
    for (lines[0..n]) |l| {
        try w.writeAll(l);
        try w.writeByte('\n');
    }
}

fn versionLine(w: *Writer, v: Version) !void {
    try w.print("{s} {s}", .{ v.name, v.version });
    if (v.commit) |c| try w.print(" ({s})", .{c});
    try w.writeByte('\n');
}

fn versionJson(w: *Writer, v: Version) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("name");
    try s.write(v.name);
    try s.objectField("version");
    try s.write(v.version);
    try s.objectField("description");
    try s.write(v.description);
    try s.objectField("branch");
    try s.write(v.branch);
    try s.objectField("commit");
    try s.write(v.commit);
    try s.objectField("date");
    try s.write(v.date);
    try s.objectField("zig");
    try s.write(v.zig);
    try s.objectField("target");
    var target_buf: [128]u8 = undefined;
    try s.write(try std.fmt.bufPrint(&target_buf, "{s}-{s}", .{ v.arch, v.os }));
    if (v.json) |extra| if (extra == .object) {
        var it = extra.object.iterator();
        while (it.next()) |e| {
            try s.objectField(e.key_ptr.*);
            try s.write(e.value_ptr.*);
        }
    };
    try s.endObject();
    try w.writeByte('\n');
}

// ---------------------------------------------------------------- doctor

/// A check's outcome. `skip` is an optional check that does not apply here.
pub const Mark = enum { ok, warn, fail, skip };

/// One check, as the report shows it.
pub const Item = struct {
    /// Stable id, `<section>.<name>`.
    id: []const u8,
    status: Mark,
    /// What was found, in plain words.
    message: []const u8,
    /// Why it matters, if the message does not say.
    why: ?[]const u8 = null,
    /// The exact command (one per line) that fixes it. Shown only for
    /// warnings and failures.
    fix: []const u8 = "",
};

/// A report section: a title and the id prefixes (before the first `.`) of
/// its checks. Checks no section claims go last, under `OTHER`.
pub const Section = struct {
    title: []const u8,
    prefixes: []const []const u8,
};

pub const DoctorView = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    /// Sections in the product's order.
    sections: []const Section,
    items: []const Item,
    /// `$HOME`, shown as `~`.
    home: ?[]const u8 = null,
    /// Every check, ok ones included, and no folding.
    verbose: bool = false,
    /// The command has a `--verbose` flag, so the last line names it.
    verbose_flag: bool = true,
    /// Column where section counts end.
    width: usize = 64,
};

/// The exit code: 1 with any failure, 0 otherwise (warnings included).
pub fn exitCode(items: []const Item) u8 {
    for (items) |i| if (i.status == .fail) return 1;
    return 0;
}

fn claims(sec: Section, id: []const u8) bool {
    for (sec.prefixes) |p| {
        if (std.mem.startsWith(u8, id, p) and (id.len == p.len or id[p.len] == '.')) return true;
    }
    return false;
}

fn inSection(view: DoctorView, index: ?usize, id: []const u8) bool {
    if (index) |s| return claims(view.sections[s], id);
    for (view.sections) |sec| if (claims(sec, id)) return false;
    return true;
}

const Counts = struct {
    ok: usize = 0,
    warn: usize = 0,
    fail: usize = 0,
    skip: usize = 0,

    fn add(self: *Counts, m: Mark) void {
        switch (m) {
            .ok => self.ok += 1,
            .warn => self.warn += 1,
            .fail => self.fail += 1,
            .skip => self.skip += 1,
        }
    }

    fn total(self: Counts) usize {
        return self.ok + self.warn + self.fail + self.skip;
    }

    /// `5 ok · 1 warning · 2 failures · 1 optional`, zero counts left out
    /// (except `0 ok` when nothing else is there).
    fn format(self: Counts, buf: []u8) ![]const u8 {
        var w: Writer = .fixed(buf);
        var first = true;
        const parts = [_]struct { n: usize, one: []const u8, many: []const u8 }{
            .{ .n = self.ok, .one = "ok", .many = "ok" },
            .{ .n = self.warn, .one = "warning", .many = "warnings" },
            .{ .n = self.fail, .one = "failure", .many = "failures" },
            .{ .n = self.skip, .one = "optional", .many = "optional" },
        };
        for (parts, 0..) |part, i| {
            if (part.n == 0 and !(i == 0 and self.total() == 0)) continue;
            if (!first) try w.writeAll(" · ");
            first = false;
            try w.print("{d} {s}", .{ part.n, if (part.n == 1) part.one else part.many });
        }
        return w.buffered();
    }
};

/// The human `doctor` report. On a terminal with colour: the fang with
/// `<name> <version> doctor` and the description; otherwise a plain title
/// line. Then each non-empty section with its counts on the right. A section
/// with no warning or failure folds to that line. Warnings and failures show
/// the check id, `what`, `why` and `fix` lines; optional checks that do not
/// apply are a faint `○` line. Ok checks show only with `verbose`, and never
/// a fix. Last line: the counts, the exit code, and the `--verbose` and
/// `--json` hints.
pub fn writeDoctor(w: *Writer, look: Look, view: DoctorView) !void {
    const p = look.palette;
    var title_buf: [256]u8 = undefined;
    const title = try std.fmt.bufPrint(&title_buf, "{s} {s} doctor", .{ view.name, view.version });
    if (p != null) {
        try fang.write(w, p, &.{ title, view.description });
    } else {
        try w.writeAll(title);
        try w.writeByte('\n');
    }
    try w.writeByte('\n');

    var all: Counts = .{};
    var index: usize = 0;
    while (index <= view.sections.len) : (index += 1) {
        const sec: ?usize = if (index < view.sections.len) index else null;
        var counts: Counts = .{};
        for (view.items) |it| if (inSection(view, sec, it.id)) counts.add(it.status);
        if (counts.total() == 0) continue;
        all.ok += counts.ok;
        all.warn += counts.warn;
        all.fail += counts.fail;
        all.skip += counts.skip;

        const name = if (sec) |s| view.sections[s].title else "OTHER";
        var count_buf: [128]u8 = undefined;
        const count_text = try counts.format(&count_buf);
        try painted(w, p, .bold, name, null);
        const used = columns(name) + columns(count_text);
        try w.splatByteAll(' ', if (view.width > used + 2) view.width - used else 2);
        const count_color: ?Color = if (p) |pal|
            (if (counts.fail > 0) pal.fail else if (counts.warn > 0) pal.warn else pal.muted)
        else
            null;
        try begin(w, p, count_color, false, false);
        try w.writeAll(count_text);
        try end(w, p);
        try w.writeByte('\n');

        const folded = !view.verbose and counts.warn == 0 and counts.fail == 0;
        if (folded) continue;
        for (view.items) |it| {
            if (!inSection(view, sec, it.id)) continue;
            try writeItem(w, p, view, it);
        }
    }

    const code = exitCode(view.items);
    var sum_buf: [128]u8 = undefined;
    const sum = try all.format(&sum_buf);
    try w.writeByte('\n');
    if (p) |pal| try begin(w, p, pal.muted, false, false);
    try w.print("{s} · exit {d} · ", .{ sum, code });
    if (!view.verbose and view.verbose_flag) try w.writeAll("--verbose shows every check · ");
    try w.writeAll("--json for scripts");
    try end(w, p);
    try w.writeByte('\n');
}

fn writeItem(w: *Writer, p: ?Palette, view: DoctorView, it: Item) !void {
    switch (it.status) {
        .ok => {
            if (!view.verbose) return;
            try w.writeAll("  ");
            try glyph(w, p, if (p) |pal| pal.ok else null, "●");
            try w.print(" {s}  ", .{it.id});
            try painted(w, p, .muted, it.message, view.home);
            try w.writeByte('\n');
        },
        .skip => {
            if (p) |pal| try begin(w, p, pal.faint, false, true);
            try w.writeAll("  ○ ");
            try writeTilde(w, view.home, it.message);
            try w.writeAll(" · optional");
            try end(w, p);
            try w.writeByte('\n');
        },
        .warn, .fail => {
            try w.writeAll("  ");
            if (it.status == .warn)
                try glyph(w, p, if (p) |pal| pal.warn else null, "▲")
            else
                try glyph(w, p, if (p) |pal| pal.fail else null, "✕");
            try w.writeByte(' ');
            try painted(w, p, .bold, it.id, null);
            try w.writeByte('\n');
            try label(w, p, view.home, "what", it.message);
            if (it.why) |why| try label(w, p, view.home, "why ", why);
            var lines = std.mem.splitScalar(u8, it.fix, '\n');
            while (lines.next()) |line| if (line.len > 0) try label(w, p, view.home, "fix ", line);
        },
    }
}

fn label(w: *Writer, p: ?Palette, home: ?[]const u8, name: []const u8, text: []const u8) !void {
    try w.writeAll("    ");
    try painted(w, p, .muted, name, null);
    try w.writeAll("  ");
    try writeTilde(w, home, text);
    try w.writeByte('\n');
}

/// `doctor --json`: `{"status":<exit code>,"checks":[...]}` with real paths
/// and no decoration. `why` is left out when absent.
pub fn writeDoctorJson(w: *Writer, items: []const Item) !void {
    try std.json.Stringify.value(
        .{ .status = exitCode(items), .checks = items },
        .{ .emit_null_optional_fields = false },
        w,
    );
    try w.writeByte('\n');
}

/// Reads the `doctor` verb's result (`{"checks":[{id,status,message,fix,why?}]}`).
/// Strings are borrowed from `value`; the slice is allocated in `arena`.
pub fn parseDoctor(arena: std.mem.Allocator, value: std.json.Value) ![]Item {
    if (value != .object) return error.InvalidReport;
    const checks = value.object.get("checks") orelse return error.InvalidReport;
    if (checks != .array) return error.InvalidReport;
    const out = try arena.alloc(Item, checks.array.items.len);
    for (checks.array.items, out) |c, *o| {
        if (c != .object) return error.InvalidReport;
        const str = struct {
            fn get(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
                const v = obj.get(key) orelse return null;
                return if (v == .string) v.string else null;
            }
        }.get;
        o.* = .{
            .id = str(c.object, "id") orelse return error.InvalidReport,
            .status = std.meta.stringToEnum(
                Mark,
                str(c.object, "status") orelse return error.InvalidReport,
            ) orelse return error.InvalidReport,
            .message = str(c.object, "message") orelse "",
            .why = str(c.object, "why"),
            .fix = str(c.object, "fix") orelse "",
        };
    }
    return out;
}

// ---------------------------------------------------------------- --help

/// A command and its one-line summary.
pub const Line = struct {
    command: []const u8,
    summary: []const u8,
};

/// What the `--help` map shows. Generated from the verb schema by the CLI
/// generator's `writeHelp`; products rarely build one by hand.
pub const HelpView = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    /// What the bare command does, for USAGE. Null leaves that line out.
    bare: ?[]const u8 = null,
    /// A sample command after the tool name, shown beside `<group> <command>`.
    example: ?[]const u8 = null,
    /// START HERE: commands after the tool name, with their one line.
    start_here: []const Line = &.{},
    /// GROUPS: a group and its commands (or what it is, for a lone command).
    groups: []const Line = &.{},
};

/// The `--help` map: USAGE, START HERE, GROUPS and EVERY COMMAND, then a
/// hint that flags live under `<group> --help`. On a terminal with colour the
/// fang heads it; otherwise a plain title line.
pub fn writeHelp(w: *Writer, look: Look, view: HelpView) !void {
    const p = look.palette;
    var title_buf: [256]u8 = undefined;
    const title = try std.fmt.bufPrint(&title_buf, "{s} {s}", .{ view.name, view.version });
    if (p != null) {
        try fang.write(w, p, &.{ title, view.description });
    } else {
        try w.print("{s}\n{s}\n", .{ title, view.description });
    }

    // USAGE and START HERE share one column for their summaries.
    var width: usize = view.name.len + " <group> <command>".len;
    for (view.start_here) |e| width = @max(width, view.name.len + 1 + columns(e.command));
    width += 7;

    try heading(w, p, "USAGE");
    if (view.bare) |bare| try commandLine(w, p, view.name, "", bare, width);
    var eg_buf: [256]u8 = undefined;
    const eg = if (view.example) |e|
        try std.fmt.bufPrint(&eg_buf, "e.g. {s} {s}", .{ view.name, e })
    else
        "";
    try commandLine(w, p, view.name, "<group> <command>", eg, width);

    if (view.start_here.len > 0) {
        try heading(w, p, "START HERE");
        for (view.start_here) |e| try commandLine(w, p, view.name, e.command, e.summary, width);
    }

    if (view.groups.len > 0) {
        try heading(w, p, "GROUPS");
        var gw: usize = 0;
        for (view.groups) |g| gw = @max(gw, columns(g.command));
        for (view.groups) |g| {
            try w.writeAll("  ");
            try w.writeAll(g.command);
            try w.splatByteAll(' ', gw - columns(g.command) + 2);
            try painted(w, p, .muted, g.summary, null);
            try w.writeByte('\n');
        }
    }

    try heading(w, p, "EVERY COMMAND");
    if (p) |pal| try begin(w, p, pal.muted, false, false);
    try w.print(
        "  --json  machine output · --help  its flags · {s} skill  the guide for agents",
        .{view.name},
    );
    try end(w, p);
    try w.writeAll("\n\n");
    if (p) |pal| try begin(w, p, pal.faint, false, true);
    try w.print("{s} <group> --help lists flags, grants and examples", .{view.name});
    try end(w, p);
    try w.writeByte('\n');
}

fn heading(w: *Writer, p: ?Palette, text: []const u8) !void {
    try w.writeByte('\n');
    try painted(w, p, .muted, text, null);
    try w.writeByte('\n');
}

/// `  <name> <command>` padded to `width`, then the muted summary.
fn commandLine(
    w: *Writer,
    p: ?Palette,
    name: []const u8,
    command: []const u8,
    summary: []const u8,
    width: usize,
) !void {
    try w.writeAll("  ");
    try w.writeAll(name);
    var used = name.len;
    if (command.len > 0) {
        try w.writeByte(' ');
        try w.writeAll(command);
        used += 1 + columns(command);
    }
    if (summary.len > 0) {
        try w.splatByteAll(' ', width - used);
        try painted(w, p, .muted, summary, null);
    }
    try w.writeByte('\n');
}

// ---------------------------------------------------------------- errors

/// A failed command, as a person reads it. `--json` prints the error object
/// instead; this is for human output on stderr.
pub const ErrorView = struct {
    /// What failed, in plain words: `venom could not start venomx`.
    title: []const u8,
    /// The stable error code, e.g. `denied.insecure_path`. Its class gives
    /// the exit code.
    code: []const u8,
    /// A prefix for a one-line error, e.g. the command `lane new`.
    command: ?[]const u8 = null,
    /// Labelled lines, shown when the cause is not obvious.
    what: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// The config key or name the error is about.
    key: ?[]const u8 = null,
    /// May hold several lines.
    why: ?[]const u8 = null,
    /// A log file and its lines; the last three are shown, the last one as
    /// the failing line.
    log: ?[]const u8 = null,
    log_lines: []const []const u8 = &.{},
    /// Exact commands, one per line; several are joined with `or`.
    fix: []const u8 = "",
    /// Where to look next, e.g. `venom doctor checks the rest`.
    next: ?[]const u8 = null,
    /// `$HOME`, shown as `~`.
    home: ?[]const u8 = null,
};

/// The exit code for an error code: its class number.
pub fn errorExit(code: []const u8) u8 {
    return proto.errors.exitCode(code);
}

/// A human error. First line `✕ <title>`; when any of what, path, why, log
/// or fix is set, those follow as labelled lines between blank lines.
/// Last line, faint: `code <code> · exit <n>` and `next`.
pub fn writeError(w: *Writer, look: Look, view: ErrorView) !void {
    const p = look.palette;
    const fail: ?Color = if (p) |pal| pal.fail else null;
    const detailed = view.what != null or
        view.path != null or
        view.key != null or
        view.why != null or
        view.log != null or
        view.fix.len > 0;

    if (detailed) {
        try begin(w, p, fail, true, false);
        try w.writeAll("✕ ");
        if (view.command) |c| try w.print("{s}: ", .{c});
        try writeTilde(w, view.home, view.title);
        try end(w, p);
        try w.writeAll("\n\n");
        if (view.what) |what| try errorLabel(w, p, view.home, "what", what);
        if (view.path) |path| try errorLabel(w, p, view.home, "path", path);
        if (view.key) |key| try errorLabel(w, p, null, "key", key);
        if (view.why) |why| try errorLabel(w, p, view.home, "why", why);
        if (view.log) |log| {
            try errorLabel(w, p, view.home, "log", log);
            const lines = view.log_lines[view.log_lines.len -| 3..];
            for (lines, 0..) |l, i| {
                const last = i + 1 == lines.len;
                try w.splatByteAll(' ', 8);
                if (p) |pal| try begin(w, p, if (last) pal.fail else pal.faint, false, !last);
                try writeTilde(w, view.home, l);
                try end(w, p);
                try w.writeByte('\n');
            }
        }
        if (view.fix.len > 0) {
            try w.writeAll("  ");
            try painted(w, p, .muted, "fix   ", null);
            var first = true;
            var it = std.mem.splitScalar(u8, view.fix, '\n');
            while (it.next()) |cmd| {
                if (cmd.len == 0) continue;
                if (!first) try painted(w, p, .muted, "   or   ", null);
                first = false;
                try writeTilde(w, view.home, cmd);
            }
            try w.writeByte('\n');
        }
        try w.writeByte('\n');
    } else {
        try begin(w, p, fail, true, false);
        try w.writeAll("✕ ");
        try end(w, p);
        if (view.command) |c| {
            try painted(w, p, .bold, c, null);
            try w.writeAll(": ");
        }
        try writeTilde(w, view.home, view.title);
        try w.writeByte('\n');
    }

    if (p) |pal| try begin(w, p, pal.faint, false, true);
    try w.print("  code {s} · exit {d}", .{ view.code, errorExit(view.code) });
    if (view.next) |n| try w.print(" · {s}", .{n});
    try end(w, p);
    try w.writeByte('\n');
}

/// `  <name>  <text>`; extra lines of `text` line up under the first.
fn errorLabel(
    w: *Writer,
    p: ?Palette,
    home: ?[]const u8,
    name: []const u8,
    text: []const u8,
) !void {
    try w.writeAll("  ");
    try painted(w, p, .muted, name, null);
    try w.splatByteAll(' ', 6 - name.len);
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try w.splatByteAll(' ', 8);
        first = false;
        try writeTilde(w, home, l);
        try w.writeByte('\n');
    }
}
