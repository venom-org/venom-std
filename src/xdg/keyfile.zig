//! keyfile: a parser for the key-file format of the Desktop Entry
//! specification (version 1.5): `.desktop` files, icon theme `index.theme`
//! files and other files in the same ini-like shape.
//!
//! The parser is group-generic: it knows nothing about desktop entries. It
//! splits a file into groups of `Key=Value` and `Key[locale]=Value` entries
//! and leaves each value as the raw text of the line. Typed access is by
//! function: `unescape` (strings), `parseList` (`;`-separated lists) and
//! `parseBool`. `Group.getLocalized` picks the best localized value.
//!
//! The input is untrusted. Parsing never panics on any byte sequence and is
//! bounded by `Limits`: a file over the limits, with invalid UTF-8, a NUL
//! byte, a malformed line or a duplicate group is rejected
//! as a whole. A key repeated in a group keeps its first value; later ones are
//! ignored. A parsed `KeyFile` borrows the input bytes, which must outlive
//! it.

const std = @import("std");

pub const Limits = struct {
    /// Largest accepted file.
    max_bytes: usize = 1 << 20,
    /// Longest accepted line, comments included.
    max_line: usize = 16 << 10,
    max_groups: usize = 4096,
    /// Entries over the whole file.
    max_entries: usize = 16 << 10,
};

pub const ParseError = error{
    FileTooLarge,
    LineTooLong,
    TooManyGroups,
    TooManyEntries,
    /// Not valid UTF-8, or it holds a NUL byte.
    InvalidEncoding,
    /// A line that is no comment, group header or entry, or an entry before
    /// the first group header.
    InvalidLine,
    InvalidGroupName,
    InvalidKey,
    DuplicateGroup,
    OutOfMemory,
};

pub const ValueError = error{ InvalidEscape, InvalidBool, OutOfMemory };

const max_group_name = 256;
const max_locale = 64;

pub const Entry = struct {
    key: []const u8,
    /// The text between `[` and `]` of `Key[locale]`, as written.
    locale: ?[]const u8,
    /// Raw value: escapes are not processed.
    value: []const u8,
};

pub const Group = struct {
    name: []const u8,
    entries: []const Entry,

    /// The raw value of the unlocalized `key`.
    pub fn get(self: Group, key: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            if (e.locale == null and std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    /// The raw value of `key` for the first of `locales` that has one, then
    /// the unlocalized value. For each locale (`lang_COUNTRY.ENCODING@MODIFIER`,
    /// as in `$LC_MESSAGES`; the encoding is ignored) the entries tried are,
    /// in order, `lang_COUNTRY@MODIFIER`, `lang_COUNTRY`, `lang@MODIFIER`
    /// and `lang`, skipping those the locale has no parts for. `C`, `POSIX`
    /// and malformed locales match nothing.
    pub fn getLocalized(
        self: Group,
        key: []const u8,
        locales: []const []const u8,
    ) ?[]const u8 {
        for (locales) |text| {
            const loc = Locale.parse(text) orelse continue;
            var buf: [Locale.max_candidate]u8 = undefined;
            var i: usize = 0;
            while (loc.candidate(&buf, i)) |name| : (i += 1) {
                if (name.len == 0) continue;
                if (self.find(key, name)) |v| return v;
            }
        }
        return self.get(key);
    }

    fn find(self: Group, key: []const u8, locale: []const u8) ?[]const u8 {
        for (self.entries) |e| {
            const l = e.locale orelse continue;
            if (std.mem.eql(u8, l, locale) and std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }
};

/// A locale name split into the parts the key-file matching uses.
pub const Locale = struct {
    lang: []const u8,
    country: ?[]const u8,
    modifier: ?[]const u8,

    const max_candidate = 3 * max_locale + 2;

    /// Splits `lang_COUNTRY.ENCODING@MODIFIER`. Null for the `C` and `POSIX`
    /// locales, an empty language or a part longer than 64 bytes.
    pub fn parse(text: []const u8) ?Locale {
        var rest = text;
        var modifier: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, '@')) |i| {
            modifier = rest[i + 1 ..];
            rest = rest[0..i];
        }
        if (std.mem.indexOfScalar(u8, rest, '.')) |i| rest = rest[0..i];
        var country: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, '_')) |i| {
            country = rest[i + 1 ..];
            rest = rest[0..i];
        }
        if (modifier) |m| if (m.len == 0) {
            modifier = null;
        };
        if (country) |c| if (c.len == 0) {
            country = null;
        };
        if (rest.len == 0 or
            std.mem.eql(u8, rest, "C") or
            std.mem.eql(u8, rest, "POSIX")) return null;
        if (rest.len > max_locale or
            (if (country) |c| c.len else 0) > max_locale or
            (if (modifier) |m| m.len else 0) > max_locale) return null;
        return .{ .lang = rest, .country = country, .modifier = modifier };
    }

    /// The `i`th match name, best first; empty when this locale lacks the
    /// parts it needs; null past the last.
    fn candidate(self: Locale, buf: *[max_candidate]u8, i: usize) ?[]const u8 {
        const country = self.country orelse "";
        const modifier = self.modifier orelse "";
        return switch (i) {
            0 => if (country.len > 0 and modifier.len > 0)
                std.fmt.bufPrint(buf, "{s}_{s}@{s}", .{ self.lang, country, modifier }) catch ""
            else
                "",
            1 => if (country.len > 0)
                std.fmt.bufPrint(buf, "{s}_{s}", .{ self.lang, country }) catch ""
            else
                "",
            2 => if (modifier.len > 0)
                std.fmt.bufPrint(buf, "{s}@{s}", .{ self.lang, modifier }) catch ""
            else
                "",
            3 => self.lang,
            else => null,
        };
    }
};

pub const KeyFile = struct {
    groups: []const Group,
    all_entries: []const Entry,

    /// Parses `bytes`. The result borrows from `bytes`.
    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) ParseError!KeyFile {
        if (bytes.len > limits.max_bytes) return error.FileTooLarge;
        if (!std.unicode.utf8ValidateSlice(bytes) or
            std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidEncoding;

        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(gpa);
        var groups: std.ArrayList(Group) = .empty;
        defer groups.deinit(gpa);
        // Where each group's entries start in `entries`.
        var starts: std.ArrayList(usize) = .empty;
        defer starts.deinit(gpa);
        var group_names: std.StringHashMapUnmanaged(void) = .empty;
        defer group_names.deinit(gpa);
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        defer keys.deinit(gpa);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            if (raw_line.len > limits.max_line) return error.LineTooLong;
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            if (line[0] == '[') {
                const name = try groupName(line);
                if (groups.items.len >= limits.max_groups) return error.TooManyGroups;
                const slot = try group_names.getOrPut(gpa, name);
                if (slot.found_existing) return error.DuplicateGroup;
                try groups.append(gpa, .{ .name = name, .entries = &.{} });
                try starts.append(gpa, entries.items.len);
                keys.clearRetainingCapacity();
                continue;
            }

            if (groups.items.len == 0) return error.InvalidLine;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidLine;
            const key_text = std.mem.trimEnd(u8, line[0..eq], " \t");
            const entry = try parseKey(key_text);
            if (entries.items.len >= limits.max_entries) return error.TooManyEntries;
            const slot = try keys.getOrPut(gpa, key_text);
            if (slot.found_existing) continue;
            try entries.append(gpa, .{
                .key = entry.key,
                .locale = entry.locale,
                .value = std.mem.trimStart(u8, line[eq + 1 ..], " \t"),
            });
        }

        const owned = try entries.toOwnedSlice(gpa);
        errdefer gpa.free(owned);
        const out = try groups.toOwnedSlice(gpa);
        for (out, 0..) |*g, i| {
            const end = if (i + 1 < starts.items.len) starts.items[i + 1] else owned.len;
            g.entries = owned[starts.items[i]..end];
        }
        return .{ .groups = out, .all_entries = owned };
    }

    pub fn deinit(self: KeyFile, gpa: std.mem.Allocator) void {
        gpa.free(self.groups);
        gpa.free(self.all_entries);
    }

    pub fn group(self: KeyFile, name: []const u8) ?Group {
        for (self.groups) |g| if (std.mem.eql(u8, g.name, name)) return g;
        return null;
    }
};

fn groupName(line: []const u8) error{InvalidGroupName}![]const u8 {
    if (line.len < 3 or line[line.len - 1] != ']') return error.InvalidGroupName;
    const name = line[1 .. line.len - 1];
    if (name.len > max_group_name) return error.InvalidGroupName;
    for (name) |ch| if (ch == '[' or ch == ']' or ch < 0x20 or ch == 0x7f) {
        return error.InvalidGroupName;
    };
    return name;
}

/// `Key` or `Key[locale]`: the key is ASCII letters, digits and `-`.
fn parseKey(text: []const u8) error{InvalidKey}!struct { key: []const u8, locale: ?[]const u8 } {
    var key = text;
    var locale: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, text, '[')) |i| {
        if (text[text.len - 1] != ']') return error.InvalidKey;
        const l = text[i + 1 .. text.len - 1];
        if (l.len == 0 or l.len > Locale.max_candidate) return error.InvalidKey;
        for (l) |ch| if (ch <= ' ' or ch == 0x7f or ch == '[' or ch == ']') return error.InvalidKey;
        key = text[0..i];
        locale = l;
    }
    if (key.len == 0) return error.InvalidKey;
    for (key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return error.InvalidKey;
    return .{ .key = key, .locale = locale };
}

/// Processes the escapes of a string value: `\s` space, `\n`, `\t`, `\r`,
/// `\\`, and `\;` and `\,` for the list separators. Any other escape, or a
/// trailing backslash, is `error.InvalidEscape`. Caller frees the result.
pub fn unescape(gpa: std.mem.Allocator, raw: []const u8) ValueError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\') {
            out.appendAssumeCapacity(raw[i]);
            continue;
        }
        i += 1;
        if (i >= raw.len) return error.InvalidEscape;
        out.appendAssumeCapacity(escapeChar(raw[i]) orelse return error.InvalidEscape);
    }
    return out.toOwnedSlice(gpa);
}

fn escapeChar(ch: u8) ?u8 {
    return switch (ch) {
        's' => ' ',
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        '\\' => '\\',
        ';' => ';',
        ',' => ',',
        else => null,
    };
}

/// Splits a list value on unescaped `;` and processes the escapes of each
/// element (`\;` is a literal semicolon). One trailing `;` is the optional
/// terminator, not an empty element. The result and its strings are all
/// allocated from `arena`; on error they are left to it.
pub fn parseList(arena: std.mem.Allocator, raw: []const u8) ValueError![]const []const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        switch (raw[i]) {
            '\\' => i += 1,
            ';' => {
                try items.append(arena, try unescape(arena, raw[start..i]));
                start = i + 1;
            },
            else => {},
        }
    }
    if (start < raw.len) try items.append(arena, try unescape(arena, raw[start..]));
    return items.items;
}

/// `true` or `false`, exactly.
pub fn parseBool(raw: []const u8) error{InvalidBool}!bool {
    if (std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "false")) return false;
    return error.InvalidBool;
}

// --- tests ---

const t = std.testing;

test "keyfile: groups, entries, comments and whitespace" {
    const src =
        "# comment\n" ++
        "\n" ++
        "[Desktop Entry]\r\n" ++
        "Name = Files\n" ++
        "  Exec=files %U  \n" ++
        "# another\n" ++
        "[Other Group]\n" ++
        "Name=Other\n" ++
        "Empty=\n";
    const kf = try KeyFile.parse(t.allocator, src, .{});
    defer kf.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), kf.groups.len);
    const de = kf.group("Desktop Entry").?;
    try t.expectEqualStrings("Files", de.get("Name").?);
    try t.expectEqualStrings("files %U", de.get("Exec").?);
    try t.expectEqualStrings("Other", kf.group("Other Group").?.get("Name").?);
    try t.expectEqualStrings("", kf.group("Other Group").?.get("Empty").?);
    try t.expect(de.get("Empty") == null);
    try t.expect(kf.group("Missing") == null);
}

test "keyfile: locale matching order" {
    const src =
        "[G]\n" ++
        "Name=default\n" ++
        "Name[sr]=sr\n" ++
        "Name[sr@Latn]=sr@Latn\n" ++
        "Name[sr_YU]=sr_YU\n" ++
        "Name[sr_YU@Latn]=sr_YU@Latn\n" ++
        "Name[de]=de\n";
    const kf = try KeyFile.parse(t.allocator, src, .{});
    defer kf.deinit(t.allocator);
    const g = kf.group("G").?;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "sr_YU.UTF-8@Latn", "sr_YU@Latn" },
        .{ "sr_YU@Cyrl", "sr_YU" },
        .{ "sr@Latn", "sr@Latn" },
        .{ "sr_RS@Latn", "sr@Latn" },
        .{ "sr_RS", "sr" },
        .{ "de_AT.UTF-8", "de" },
        .{ "fr_FR", "default" },
        .{ "C", "default" },
        .{ "POSIX", "default" },
        .{ "", "default" },
        .{ "_YU", "default" },
    };
    for (cases) |c| try t.expectEqualStrings(c[1], g.getLocalized("Name", &.{c[0]}).?);
    // The first locale that matches wins; the default comes last.
    try t.expectEqualStrings("de", g.getLocalized("Name", &.{ "fr", "de", "sr" }).?);
    try t.expectEqualStrings("default", g.getLocalized("Name", &.{}).?);
    try t.expect(g.getLocalized("Missing", &.{"de"}) == null);
}

test "keyfile: invalid files" {
    const bad = [_]struct { []const u8, anyerror }{
        .{ "Name=x\n", error.InvalidLine },
        .{ "[G]\nnot an entry\n", error.InvalidLine },
        .{ "[G\nName=x\n", error.InvalidGroupName },
        .{ "[]\n", error.InvalidGroupName },
        .{ "[a[b]\n", error.InvalidGroupName },
        .{ "[G]\n[G]\n", error.DuplicateGroup },
        .{ "[G]\n=x\n", error.InvalidKey },
        .{ "[G]\nNa me=x\n", error.InvalidKey },
        .{ "[G]\nName[]=x\n", error.InvalidKey },
        .{ "[G]\nName[de=x\n", error.InvalidKey },
        .{ "[G]\nName[a b]=x\n", error.InvalidKey },
        .{ "[G]\nName=\xff\n", error.InvalidEncoding },
        .{ "[G]\nName=a\x00b\n", error.InvalidEncoding },
    };
    for (bad) |c| try t.expectError(c[1], KeyFile.parse(t.allocator, c[0], .{}));
    // The same key in different groups is fine.
    const ok = try KeyFile.parse(t.allocator, "[A]\nName=x\n[B]\nName=y\n", .{});
    ok.deinit(t.allocator);
}

test "keyfile: a repeated key keeps the first value" {
    const kf = try KeyFile.parse(
        t.allocator,
        "[G]\nName=a\nName=b\nName[de]=x\nName[de]=y\n[H]\nName=c\n",
        .{},
    );
    defer kf.deinit(t.allocator);
    const g = kf.group("G").?;
    try t.expectEqualStrings("a", g.get("Name").?);
    try t.expectEqualStrings("x", g.getLocalized("Name", &.{"de"}).?);
    try t.expectEqual(@as(usize, 2), g.entries.len);
    try t.expectEqualStrings("c", kf.group("H").?.get("Name").?);
}

test "keyfile: an index.theme with hundreds of groups" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    try src.appendSlice(t.allocator, "[Icon Theme]\nName=Hicolor\n");
    for (0..700) |i| {
        const sec = try std.fmt.allocPrint(t.allocator, "[{d}x{d}/apps]\nSize={d}\n", .{ i, i, i });
        defer t.allocator.free(sec);
        try src.appendSlice(t.allocator, sec);
    }
    const kf = try KeyFile.parse(t.allocator, src.items, .{});
    defer kf.deinit(t.allocator);
    try t.expectEqual(@as(usize, 701), kf.groups.len);
}

test "keyfile: locale parts at the length limit" {
    const part: [64]u8 = @splat('a');
    const loc: []const u8 = &(part ++ "_".* ++ part ++ "@".* ++ part);
    const src = "[G]\nName=d\nName[" ++ loc[0..] ++ "]=full\n";
    const kf = try KeyFile.parse(t.allocator, src, .{});
    defer kf.deinit(t.allocator);
    const g = kf.group("G").?;
    try t.expectEqualStrings("full", g.getLocalized("Name", &.{loc}).?);
    try t.expectEqualStrings("d", g.getLocalized("Name", &.{"b"}).?);
}

test "keyfile: no leaks when allocation fails" {
    const Run = struct {
        fn run(a: std.mem.Allocator) !void {
            const kf = try KeyFile.parse(a, "[A]\nX=1\nY=2\n[B]\nX=3\nX=4\n", .{});
            kf.deinit(a);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Run.run, .{});
}

test "keyfile: limits" {
    try t.expectError(
        error.FileTooLarge,
        KeyFile.parse(t.allocator, "[G]\nA=1\n", .{ .max_bytes = 4 }),
    );
    try t.expectError(
        error.LineTooLong,
        KeyFile.parse(t.allocator, "[G]\nA=12345678\n", .{ .max_line = 8 }),
    );
    try t.expectError(
        error.TooManyGroups,
        KeyFile.parse(t.allocator, "[A]\n[B]\n", .{ .max_groups = 1 }),
    );
    try t.expectError(
        error.TooManyEntries,
        KeyFile.parse(t.allocator, "[A]\nX=1\nY=2\n", .{ .max_entries = 1 }),
    );
}

test "keyfile: string escapes" {
    const a = t.allocator;
    const ok = try unescape(a, "a\\sb\\nc\\td\\re\\\\f\\;g\\,h");
    defer a.free(ok);
    try t.expectEqualStrings("a b\nc\td\re\\f;g,h", ok);
    for ([_][]const u8{ "\\", "abc\\", "\\x", "\\0", "\\ " }) |bad|
        try t.expectError(error.InvalidEscape, unescape(a, bad));
}

test "keyfile: lists and booleans" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try parseList(a, "one;two\\;half;th\\sree;");
    try t.expectEqual(@as(usize, 3), l.len);
    try t.expectEqualStrings("one", l[0]);
    try t.expectEqualStrings("two;half", l[1]);
    try t.expectEqualStrings("th ree", l[2]);
    try t.expectEqual(@as(usize, 0), (try parseList(a, "")).len);
    const empties = try parseList(a, ";;");
    try t.expectEqual(@as(usize, 2), empties.len);
    try t.expectEqual(@as(usize, 1), (try parseList(a, "solo")).len);
    try t.expectError(error.InvalidEscape, parseList(a, "a;b\\"));
    try t.expectError(error.InvalidEscape, parseList(a, "a\\q;b"));

    try t.expect(try parseBool("true"));
    try t.expect(!try parseBool("false"));
    for ([_][]const u8{ "", "True", "1", "yes", "true " }) |bad|
        try t.expectError(error.InvalidBool, parseBool(bad));
}

fn fuzzOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const n = smith.slice(&buf);
    const kf = KeyFile.parse(t.allocator, buf[0..n], .{ .max_line = 512 }) catch return;
    defer kf.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for (kf.groups) |g| for (g.entries) |e| {
        _ = g.getLocalized(e.key, &.{ "sr_YU.UTF-8@Latn", e.locale orelse "x" });
        _ = parseList(arena.allocator(), e.value) catch {};
        _ = parseBool(e.value) catch {};
        if (unescape(t.allocator, e.value)) |s| t.allocator.free(s) else |_| {}
        _ = Locale.parse(e.locale orelse "");
    };
}

test "keyfile: fuzz arbitrary bytes" {
    try t.fuzz({}, fuzzOne, .{});
}
