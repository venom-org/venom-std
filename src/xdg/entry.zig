//! entry: a typed view of the `[Desktop Entry]` group of a desktop file, and
//! of its `[Desktop Action <id>]` groups.
//!
//! `DesktopEntry.parse` reads the file with `keyfile`, decodes the known keys
//! (strings unescaped, lists split, booleans checked, `Name`, `GenericName`,
//! `Comment` and `Keywords` localized for the given locales) and copies
//! everything into storage the entry owns, so the input need not outlive it.
//! A file that is not valid, or has a malformed value in a key this view
//! reads, is an error. Unknown keys and groups are ignored. `Exec` is kept as
//! the unescaped string; `exec.argv` turns it into arguments.

const std = @import("std");
const keyfile = @import("keyfile.zig");

pub const Error = keyfile.ParseError || keyfile.ValueError || error{
    MissingDesktopEntry,
    MissingType,
    MissingName,
};

pub const Type = enum { application, link, directory, unknown };

pub const Action = struct {
    id: []const u8,
    name: []const u8,
    icon: ?[]const u8,
    exec: ?[]const u8,
};

pub const Options = struct {
    /// Locale names in order of preference, e.g. from `$LANGUAGE`, or
    /// `$LC_MESSAGES`: `sr_YU.UTF-8@Latn`. See `keyfile.Group.getLocalized`.
    locales: []const []const u8 = &.{},
    limits: keyfile.Limits = .{},
};

pub const DesktopEntry = struct {
    arena: std.heap.ArenaAllocator,
    type: Type,
    name: []const u8,
    generic_name: ?[]const u8 = null,
    comment: ?[]const u8 = null,
    keywords: []const []const u8 = &.{},
    categories: []const []const u8 = &.{},
    icon: ?[]const u8 = null,
    exec: ?[]const u8 = null,
    try_exec: ?[]const u8 = null,
    path: ?[]const u8 = null,
    terminal: bool = false,
    no_display: bool = false,
    hidden: bool = false,
    only_show_in: []const []const u8 = &.{},
    not_show_in: []const []const u8 = &.{},
    /// The actions listed in `Actions` that have a `[Desktop Action <id>]`
    /// group with a `Name`, in the listed order.
    actions: []const Action = &.{},

    pub fn deinit(self: *DesktopEntry) void {
        self.arena.deinit();
    }

    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, options: Options) Error!DesktopEntry {
        const kf = try keyfile.KeyFile.parse(gpa, bytes, options.limits);
        defer kf.deinit(gpa);
        const g = kf.group("Desktop Entry") orelse return error.MissingDesktopEntry;

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const r: Reader = .{ .a = a, .locales = options.locales };

        const type_text = (try r.string(g, "Type", false)) orelse return error.MissingType;
        var e: DesktopEntry = .{
            .arena = undefined,
            .type = std.meta.stringToEnum(Type, lower(type_text)) orelse .unknown,
            .name = (try r.string(g, "Name", true)) orelse return error.MissingName,
        };
        e.generic_name = try r.string(g, "GenericName", true);
        e.comment = try r.string(g, "Comment", true);
        e.keywords = try r.list(g, "Keywords", true);
        e.categories = try r.list(g, "Categories", false);
        e.icon = try r.string(g, "Icon", false);
        e.exec = try r.string(g, "Exec", false);
        e.try_exec = try r.string(g, "TryExec", false);
        e.path = try r.string(g, "Path", false);
        e.terminal = try r.boolean(g, "Terminal");
        e.no_display = try r.boolean(g, "NoDisplay");
        e.hidden = try r.boolean(g, "Hidden");
        e.only_show_in = try r.list(g, "OnlyShowIn", false);
        e.not_show_in = try r.list(g, "NotShowIn", false);

        var actions: std.ArrayList(Action) = .empty;
        for (try r.list(g, "Actions", false)) |id| {
            if (!validActionId(id)) continue;
            const group_name = try std.fmt.allocPrint(a, "Desktop Action {s}", .{id});
            const ag = kf.group(group_name) orelse continue;
            try actions.append(a, .{
                .id = id,
                .name = (try r.string(ag, "Name", true)) orelse continue,
                .icon = try r.string(ag, "Icon", false),
                .exec = try r.string(ag, "Exec", false),
            });
        }
        e.actions = actions.items;
        e.arena = arena;
        return e;
    }
};

/// The type names are case sensitive in the spec; accepting only the exact
/// spellings keeps `Application` and nothing else an application.
fn lower(s: []const u8) []const u8 {
    if (std.mem.eql(u8, s, "Application")) return "application";
    if (std.mem.eql(u8, s, "Link")) return "link";
    if (std.mem.eql(u8, s, "Directory")) return "directory";
    return "unknown";
}

fn validActionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    return true;
}

const Reader = struct {
    a: std.mem.Allocator,
    locales: []const []const u8,

    fn raw(self: Reader, g: keyfile.Group, key: []const u8, localized: bool) ?[]const u8 {
        return if (localized) g.getLocalized(key, self.locales) else g.get(key);
    }

    fn string(self: Reader, g: keyfile.Group, key: []const u8, localized: bool) Error!?[]const u8 {
        const v = self.raw(g, key, localized) orelse return null;
        return try keyfile.unescape(self.a, v);
    }

    fn list(self: Reader, g: keyfile.Group, key: []const u8, localized: bool) Error![]const []const u8 {
        const v = self.raw(g, key, localized) orelse return &.{};
        return try keyfile.parseList(self.a, v);
    }

    fn boolean(self: Reader, g: keyfile.Group, key: []const u8) Error!bool {
        const v = self.raw(g, key, false) orelse return false;
        return try keyfile.parseBool(v);
    }
};

// --- tests ---

const t = std.testing;

const sample =
    "[Desktop Entry]\n" ++
    "Type=Application\n" ++
    "Name=Editor\n" ++
    "Name[de]=Bearbeiter\n" ++
    "Name[de_AT]=Editor AT\n" ++
    "GenericName=Text Editor\n" ++
    "Comment=Edit\\stext\n" ++
    "Keywords=text;edit\\;x;\n" ++
    "Keywords[de]=Text;\n" ++
    "Categories=Utility;TextEditor;\n" ++
    "Icon=editor\n" ++
    "Exec=editor %F\n" ++
    "TryExec=editor\n" ++
    "Path=/tmp\n" ++
    "Terminal=true\n" ++
    "NoDisplay=false\n" ++
    "OnlyShowIn=GNOME;KDE;\n" ++
    "NotShowIn=X-Foo;\n" ++
    "Actions=new;missing;bad/id;nameless;\n" ++
    "\n" ++
    "[Desktop Action new]\n" ++
    "Name=New Window\n" ++
    "Name[de]=Neues Fenster\n" ++
    "Exec=editor --new\n" ++
    "Icon=window-new\n" ++
    "\n" ++
    "[Desktop Action nameless]\n" ++
    "Exec=editor\n" ++
    "\n" ++
    "[X-Other]\n" ++
    "Foo=bar\n";

test "entry: typed view of a full file" {
    var e = try DesktopEntry.parse(t.allocator, sample, .{});
    defer e.deinit();
    try t.expectEqual(Type.application, e.type);
    try t.expectEqualStrings("Editor", e.name);
    try t.expectEqualStrings("Text Editor", e.generic_name.?);
    try t.expectEqualStrings("Edit text", e.comment.?);
    try t.expectEqual(@as(usize, 2), e.keywords.len);
    try t.expectEqualStrings("edit;x", e.keywords[1]);
    try t.expectEqual(@as(usize, 2), e.categories.len);
    try t.expectEqualStrings("editor", e.icon.?);
    try t.expectEqualStrings("editor %F", e.exec.?);
    try t.expectEqualStrings("editor", e.try_exec.?);
    try t.expectEqualStrings("/tmp", e.path.?);
    try t.expect(e.terminal);
    try t.expect(!e.no_display);
    try t.expect(!e.hidden);
    try t.expectEqual(@as(usize, 2), e.only_show_in.len);
    try t.expectEqualStrings("KDE", e.only_show_in[1]);
    try t.expectEqualStrings("X-Foo", e.not_show_in[0]);
    try t.expectEqual(@as(usize, 1), e.actions.len);
    try t.expectEqualStrings("new", e.actions[0].id);
    try t.expectEqualStrings("New Window", e.actions[0].name);
    try t.expectEqualStrings("editor --new", e.actions[0].exec.?);
}

test "entry: localized values" {
    var e = try DesktopEntry.parse(t.allocator, sample, .{ .locales = &.{"de_AT.UTF-8"} });
    defer e.deinit();
    try t.expectEqualStrings("Editor AT", e.name);
    try t.expectEqualStrings("Text", e.keywords[0]);
    try t.expectEqualStrings("Neues Fenster", e.actions[0].name);
    var fr = try DesktopEntry.parse(t.allocator, sample, .{ .locales = &.{ "fr_FR", "de" } });
    defer fr.deinit();
    try t.expectEqualStrings("Bearbeiter", fr.name);
}

test "entry: invalid files" {
    const bad = [_]struct { []const u8, anyerror }{
        .{ "[Other]\nName=x\n", error.MissingDesktopEntry },
        .{ "[Desktop Entry]\nName=x\n", error.MissingType },
        .{ "[Desktop Entry]\nType=Application\n", error.MissingName },
        .{ "[Desktop Entry]\nType=Application\nName=x\nTerminal=yes\n", error.InvalidBool },
        .{ "[Desktop Entry]\nType=Application\nName=x\\q\n", error.InvalidEscape },
        .{ "Type=Application\n", error.InvalidLine },
    };
    for (bad) |c| try t.expectError(c[1], DesktopEntry.parse(t.allocator, c[0], .{}));
    var e = try DesktopEntry.parse(t.allocator, "[Desktop Entry]\nType=Service\nName=x\n", .{});
    defer e.deinit();
    try t.expectEqual(Type.unknown, e.type);
}

fn fuzzOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const n = smith.slice(&buf);
    var e = DesktopEntry.parse(t.allocator, buf[0..n], .{
        .locales = &.{"de_AT.UTF-8@x"},
        .limits = .{ .max_line = 512 },
    }) catch return;
    defer e.deinit();
}

test "entry: a repeated key keeps the first value" {
    var e = try DesktopEntry.parse(t.allocator, "[Desktop Entry]\nType=Application\nName=x\nName=y\n", .{});
    defer e.deinit();
    try t.expectEqualStrings("x", e.name);
}

test "entry: fuzz arbitrary bytes" {
    try t.fuzz({}, fuzzOne, .{});
}

test "entry: fuzz seeded with a valid file" {
    var rng: std.Random.DefaultPrng = .init(1);
    var buf: [sample.len]u8 = undefined;
    for (0..200) |_| {
        @memcpy(&buf, sample);
        for (0..4) |_| buf[rng.random().uintLessThan(usize, buf.len)] = rng.random().int(u8);
        var e = DesktopEntry.parse(t.allocator, &buf, .{}) catch continue;
        e.deinit();
    }
}
