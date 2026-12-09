//! Config keys: dotted field paths whose map entry names may be quoted
//! (`presets."venom.settings".width`). Splitting and checking keys against a
//! config type, resolving unquoted entry names, and finding or removing a key
//! in a parsed JSON tree. No layers and no store state.

const std = @import("std");
const json = @import("json.zig");
const reflect = @import("reflect.zig");
const fields = reflect.fields;
const isMap = reflect.isMap;
const isTable = reflect.isTable;

/// Entry names: non-empty, no `"` (the key quote) and no control bytes.
pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (c == '"' or c < 0x20 or c == 0x7f) return false;
    return true;
}

/// An unquoted entry name (or name plus field path): no empty segments.
pub fn validUnquoted(key: []const u8) bool {
    return validName(key) and
        key[0] != '.' and
        key[key.len - 1] != '.' and
        std.mem.indexOf(u8, key, "..") == null;
}

pub const NameSegment = struct { name: []const u8, rest: []const u8 };

/// Splits `"name"` or `"name".rest` off a key.
pub fn splitName(key: []const u8) ?NameSegment {
    if (key.len < 2 or key[0] != '"') return null;
    const close = std.mem.indexOfScalarPos(u8, key, 1, '"') orelse return null;
    const after = key[close + 1 ..];
    if (after.len == 0) return .{ .name = key[1..close], .rest = "" };
    if (after[0] != '.' or after.len == 1) return null;
    return .{ .name = key[1..close], .rest = after[1..] };
}

/// The segments of canonical `key`, map entry names unquoted.
pub fn split(a: std.mem.Allocator, key: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (nextSegment(key, &pos)) |part| try out.append(a, part);
    return out.items;
}

/// Next segment of a canonical key (map entry names quoted).
fn nextSegment(key: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= key.len) return null;
    const rest = key[pos.*..];
    if (rest[0] == '"') {
        const close = std.mem.indexOfScalarPos(u8, rest, 1, '"').?;
        pos.* += close + 2;
        return rest[1..close];
    }
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
    pos.* += dot + 1;
    return rest[0..dot];
}

/// Whether `key` is `parent` or a key under it.
pub fn underKey(key: []const u8, parent: []const u8) bool {
    return std.mem.startsWith(u8, key, parent) and
        (key.len == parent.len or key[parent.len] == '.');
}

pub fn validKey(comptime V: type, key: []const u8) bool {
    if (key.len == 0) return true;
    if (comptime isMap(V)) {
        if (key[0] != '"') return validUnquoted(key);
        const seg = splitName(key) orelse return false;
        return validName(seg.name) and validKey(V.cfg_map_value, seg.rest);
    }
    if (comptime @typeInfo(V) != .@"struct") return false;
    const dot = std.mem.indexOfScalar(u8, key, '.');
    const head = key[0 .. dot orelse key.len];
    inline for (comptime fields(V)) |f| if (std.mem.eql(u8, head, f.name)) {
        if (dot != null and dot.? + 1 == key.len) return false;
        return validKey(f.type, if (dot) |d| key[d + 1 ..] else "");
    };
    return false;
}

/// Writes the canonical form of `key` (map entry names quoted); see
/// `Store.canonical` in `root.zig`. `value` supplies the known entry names,
/// when loaded.
pub fn resolveKey(
    comptime V: type,
    value: ?V,
    key: []const u8,
    w: *std.Io.Writer,
) error{WriteFailed}!bool {
    if (key.len == 0) return true;
    if (comptime isMap(V)) {
        const E = V.cfg_map_value;
        var name = key;
        var rest: []const u8 = "";
        var entry: ?E = null;
        if (key[0] == '"') {
            const seg = splitName(key) orelse return false;
            name = seg.name;
            rest = seg.rest;
            if (value) |v| entry = v.get(name);
        } else {
            if (!validUnquoted(key)) return false;
            var best: ?usize = null;
            if (value) |v| for (v.entries, 0..) |e, i| {
                const n = e.name;
                if (!std.mem.startsWith(u8, key, n)) continue;
                if (key.len != n.len and (key[n.len] != '.' or !validKey(E, key[n.len + 1 ..])))
                    continue;
                if (best == null or n.len > v.entries[best.?].name.len) best = i;
            };
            if (best) |i| {
                const e = value.?.entries[i];
                name = e.name;
                rest = if (key.len == name.len) "" else key[name.len + 1 ..];
                entry = e.value;
            }
        }
        if (!validName(name)) return false;
        try w.print("\"{s}\"", .{name});
        if (rest.len == 0) return true;
        try w.writeAll(".");
        return resolveKey(E, entry, rest, w);
    }

    if (comptime @typeInfo(V) != .@"struct") return false;
    const dot = std.mem.indexOfScalar(u8, key, '.');
    const head = key[0 .. dot orelse key.len];
    inline for (comptime fields(V)) |f| if (std.mem.eql(u8, head, f.name)) {
        if (dot != null and dot.? + 1 == key.len) return false;
        try w.writeAll(head);
        if (dot == null) return true;
        try w.writeAll(".");
        return resolveKey(f.type, if (value) |v| @field(v, f.name) else null, key[dot.? + 1 ..], w);
    };

    return false;
}

/// Whether `config set` takes `text`, unquoted, at canonical `key` as a
/// string (see `json.bareText`).
pub fn textKey(comptime V: type, key: []const u8, text: []const u8) bool {
    if (key.len == 0) return json.bareText(V, text);
    if (comptime isMap(V)) {
        const seg = splitName(key) orelse return false;
        return textKey(V.cfg_map_value, seg.rest, text);
    }
    if (comptime !isTable(V)) return false;
    const dot = std.mem.indexOfScalar(u8, key, '.');
    const head = key[0 .. dot orelse key.len];
    inline for (comptime fields(V)) |f| if (std.mem.eql(u8, head, f.name)) return textKey(
        f.type,
        if (dot) |d| key[d + 1 ..] else "",
        text,
    );
    return false;
}

/// Offset of the deepest key of `key` (dotted; quoted map entry names, list
/// indexes) present in `root`, or null when its first key is absent.
pub fn keyOffset(root: json.Node, key: []const u8) ?usize {
    var node = root;
    var found: ?usize = null;
    var rest = key;
    while (rest.len > 0) {
        var part: []const u8 = undefined;
        if (rest[0] == '"') {
            const close = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return found;
            part = rest[1..close];
            rest = rest[close + 1 ..];
        } else {
            const dot = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
            part = rest[0..dot];
            rest = rest[dot..];
        }
        if (rest.len > 0) rest = rest[1..];
        switch (node.data) {
            .object => |object| {
                var hit: ?json.Field = null;
                for (object) |f| if (std.mem.eql(u8, f.key, part)) {
                    hit = f;
                };
                const f = hit orelse return found;
                found = f.offset;
                node = f.value;
            },
            .array => |items| {
                const i = std.fmt.parseInt(usize, part, 10) catch return found;
                if (i >= items.len) return found;
                found = items[i].offset;
                node = items[i];
            },
            else => return found,
        }
    }

    return found;
}

/// `node` without the value at the path `segments` (map entry names
/// unquoted), or null when it holds no value there. An object left empty
/// by the removal goes too, except `node` itself.
pub fn withoutKey(a: std.mem.Allocator, node: json.Node, segments: []const []const u8) !?json.Node {
    const object = switch (node.data) {
        .object => |o| o,
        else => return null,
    };
    var kept: std.ArrayList(json.Field) = .empty;
    var found = false;
    for (object) |f| {
        if (!std.mem.eql(u8, f.key, segments[0])) {
            try kept.append(a, f);
            continue;
        }
        if (segments.len == 1) {
            found = true;
            continue;
        }
        const inner = try withoutKey(a, f.value, segments[1..]) orelse {
            try kept.append(a, f);
            continue;
        };
        found = true;
        if (inner.data.object.len > 0)
            try kept.append(a, .{ .key = f.key, .offset = f.offset, .value = inner });
    }
    if (!found) return null;
    return .{ .offset = node.offset, .data = .{ .object = kept.items } };
}
