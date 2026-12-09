//! Strict JSON for typed config values, on `std.json` only.
//!
//! `parse` reads text into a tree that keeps object key order and the byte
//! offset of every key and value, then maps the tree onto `T`:
//!
//! - struct: an object; unknown keys fail, absent keys take the field default
//!   (an optional without one is null). A config file may name its schema in a
//!   root `"$schema"` string, which is ignored.
//! - enum: its tag name as a string. bool, integers and floats: JSON literals
//!   and numbers in range. `[]const u8`: a string. Optional: absent (or null).
//! - `[]const V`: an array; a failing element is named by its index
//!   (`rules.1.layer`).
//! - `Map(V)` and `StringMap`: an object, entries in file order; entry names
//!   are quoted in key paths (`presets."user.big".width`).
//! - `RawObject`: any JSON object, kept as a `std.json` value.
//! - `StringOrObject(O)`: a string, `false`, or an object mapped onto `O`.
//! - Recursive types work: a struct may hold a slice of itself.
//!
//! Duplicate keys always fail. A failure fills a `Diagnostic` with the key
//! path and the line and column: of the offending byte for syntax errors, of
//! the key (or of the array element) for every other error.
//!
//! `write` prints the canonical text: two-space indent, struct fields in
//! declaration order, map and array entries in their order, no null.

const std = @import("std");
const Allocator = std.mem.Allocator;
const reflect = @import("reflect.zig");

/// A map-shaped key written as an object with arbitrary entry names, such as
/// `"presets": { "venom.settings": { ... } }`.
/// Layers merge it per entry name; within one name, struct values merge
/// field by field like any struct key. Keys address an entry as
/// `presets."venom.settings"` or, unquoted, by the longest known entry name
/// (`presets.venom.settings.width`). Maps must be reached through struct
/// fields only, not through slices or optionals.
pub fn Map(comptime V: type) type {
    return struct {
        pub const cfg_map_value = V;
        pub const Entry = struct { name: []const u8, value: V };
        /// In file order; builtin entries first, then new names per layer.
        entries: []const Entry = &.{},

        pub fn get(self: @This(), name: []const u8) ?V {
            for (self.entries) |e| if (std.mem.eql(u8, e.name, name)) return e.value;
            return null;
        }

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            try jw.beginObject();
            for (self.entries) |e| {
                try jw.objectField(e.name);
                try jw.write(e.value);
            }
            try jw.endObject();
        }
    };
}

/// An open map of string values, such as environment variables or tags.
/// Unlike `Map`, it is one leaf value: a layer replaces it whole.
pub const StringMap = struct {
    pub const cfg_string_map = {};
    pub const Entry = struct { name: []const u8, value: []const u8 };
    /// In file order.
    entries: []const Entry = &.{},

    pub fn get(self: StringMap, name: []const u8) ?[]const u8 {
        for (self.entries) |e| if (std.mem.eql(u8, e.name, name)) return e.value;
        return null;
    }

    pub fn jsonStringify(self: StringMap, jw: anytype) !void {
        try jw.beginObject();
        for (self.entries) |e| {
            try jw.objectField(e.name);
            try jw.write(e.value);
        }
        try jw.endObject();
    }
};

/// Any JSON object, taken as is (for example the arguments of a verb). One
/// leaf value: its contents are not checked against a type.
pub const RawObject = struct {
    pub const cfg_raw_object = {};
    /// In file order.
    object: std.json.ObjectMap = .empty,

    pub fn jsonStringify(self: RawObject, jw: anytype) !void {
        try jw.write(std.json.Value{ .object = self.object });
    }
};

/// A value that is a string, `false` (off), or an object of type `O` (a
/// struct, such as a key bind: `"zoom"`, `false` or `{"do": "zoom", ...}`).
/// One leaf value: a layer replaces it whole, so a `Map` of them merges per
/// entry. `config set` takes text that is not `false`, `true` or `null` and
/// does not start with `{` or a quote as the string itself.
pub fn StringOrObject(comptime O: type) type {
    if (@typeInfo(O) != .@"struct") @compileError("cfg.StringOrObject: O must be a struct");
    return union(enum) {
        pub const cfg_string_or_object = O;
        string: []const u8,
        off,
        object: O,

        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            switch (self) {
                .string => |s| try jw.write(s),
                .off => try jw.write(false),
                .object => |o| try jw.write(o),
            }
        }
    };
}

pub const isStringOrObject = reflect.isChoice;

/// Whether `config set` takes `text` (trimmed, not quoted) for a value of
/// type `V` as the string itself.
pub fn bareText(comptime V: type, text: []const u8) bool {
    const U = switch (@typeInfo(V)) {
        .optional => |o| o.child,
        else => V,
    };
    if (comptime U == []const u8 or @typeInfo(U) == .@"enum") return true;
    if (comptime isStringOrObject(U)) {
        if (text.len > 0 and text[0] == '{') return false;
        for ([_][]const u8{
            "false",
            "true",
            "null",
        }) |literal| if (std.mem.eql(u8, text, literal)) return false;
        return true;
    }
    return false;
}

pub const Diagnostic = struct {
    kind: Kind = .syntax,
    /// Dotted key path to the failing value: struct fields by name, array
    /// elements by index, map entry names quoted. Empty for the root and for
    /// syntax errors.
    key: []const u8 = "",
    /// 1-based. Column counts bytes.
    line: usize = 0,
    column: usize = 0,
    /// For `wrong_type` and `out_of_range`: what the key takes.
    expected: []const u8 = "",

    pub const Kind = enum {
        syntax,
        too_deep,
        duplicate_key,
        unknown_key,
        missing_key,
        wrong_type,
        out_of_range,
        invalid_name,
    };

    /// A short human-readable reason, without the key or position.
    pub fn message(d: Diagnostic) []const u8 {
        return switch (d.kind) {
            .syntax => "not valid JSON",
            .too_deep => "nested too deep",
            .duplicate_key => "duplicate key",
            .unknown_key => "unknown key",
            .missing_key => "missing required key",
            .wrong_type => "wrong type",
            .out_of_range => "number out of range",
            .invalid_name => "invalid entry name (empty, or holds a quote or a control character)",
        };
    }

    /// Why the value failed, in plain words: `expected <what>` when the
    /// diagnostic knows what the key takes, else `message`.
    pub fn reason(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.expected.len > 0) return w.print("expected {s}", .{d.expected});
        return w.writeAll(d.message());
    }
};

pub const Error = error{ InvalidJson, OutOfMemory };

/// Deepest nesting of arrays and objects the parser accepts.
pub const max_depth = 128;

/// Parses a whole config file. `T` must be a struct. Everything returned,
/// and the diagnostic's strings, live in `arena`; `text` may be freed after.
pub fn parse(comptime T: type, arena: Allocator, text: []const u8, diag: ?*Diagnostic) Error!T {
    if (@typeInfo(T) != .@"struct") @compileError("cfg.json.parse: T must be a struct");
    const root = try build(arena, text, diag);
    var m: Mapper = .{ .arena = arena, .text = text, .diag = diag };
    return m.value(T, root, root.offset, true);
}

/// Parses one value of type `T`, such as the value given to `config set`.
/// For a string or enum key (or an optional one), text that does not start
/// with a quote is taken as the string itself: `bone` means `"bone"`. So for
/// a `StringOrObject` key, unless the text is `false`, `true`, `null` or
/// starts with `{`.
pub fn parseValue(
    comptime T: type,
    arena: Allocator,
    text: []const u8,
    diag: ?*Diagnostic,
) Error!T {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if ((trimmed.len == 0 or trimmed[0] != '"') and bareText(T, trimmed)) {
        var m: Mapper = .{ .arena = arena, .text = text, .diag = diag };
        const node: Node = .{ .offset = 0, .data = .{ .string = try arena.dupe(u8, trimmed) } };
        return m.value(T, node, 0, false);
    }
    const root = try build(arena, text, diag);
    var m: Mapper = .{ .arena = arena, .text = text, .diag = diag };
    return m.value(T, root, root.offset, false);
}

/// Writes `value` as canonical JSON, without a trailing newline.
pub fn write(comptime T: type, value: T, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try std.json.Stringify.value(
        value,
        .{ .whitespace = .indent_2, .emit_null_optional_fields = false },
        w,
    );
}

/// `write` into a new buffer owned by `gpa`.
pub fn writeAlloc(comptime T: type, gpa: Allocator, value: T) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(T, value, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The parsed tree of a JSON text, which the config store's layer merge walks
/// itself: like `std.json.Value`, but objects keep duplicate keys, and every
/// key and value its byte offset, for error positions.
pub const Node = struct {
    offset: usize,
    data: union(enum) {
        null,
        bool: bool,
        number: []const u8,
        string: []const u8,
        array: []const Node,
        object: []const Field,
    },
};

pub const Field = struct { key: []const u8, offset: usize, value: Node };

/// Parses `text` into a tree in `arena`, without mapping it onto a type.
pub fn parseTree(arena: Allocator, text: []const u8, diag: ?*Diagnostic) Error!Node {
    return build(arena, text, diag);
}

/// Maps `node`, a node of the tree of `text`, onto `V` like `parse` does.
/// `key` is the node's key path, which a diagnostic's key extends; `at` is
/// where its own errors are reported (its key, or itself in an array).
pub fn mapNode(
    comptime V: type,
    arena: Allocator,
    text: []const u8,
    node: Node,
    at: usize,
    key: []const u8,
    diag: ?*Diagnostic,
) Error!V {
    var m: Mapper = .{ .arena = arena, .text = text, .diag = diag };
    try m.path.appendSlice(arena, key);
    return m.value(V, node, at, false);
}

pub const Position = struct { line: usize, column: usize };

/// The 1-based line and column (in bytes) of `offset` in `text`.
pub fn position(text: []const u8, offset: usize) Position {
    const end = @min(offset, text.len);
    var line: usize = 1;
    var start: usize = 0;
    for (text[0..end], 0..) |c, i| if (c == '\n') {
        line += 1;
        start = i + 1;
    };
    return .{ .line = line, .column = end - start + 1 };
}

fn build(arena: Allocator, text: []const u8, diag: ?*Diagnostic) Error!Node {
    var b: Builder = .{ .arena = arena, .text = text, .scanner = .initCompleteInput(arena, text) };
    defer b.scanner.deinit();
    const root = b.value(0) catch |err| return b.fail(err, diag);
    const end = b.scanner.next() catch |err| return b.fail(err, diag);
    std.debug.assert(end == .end_of_document);
    return root;
}

const Builder = struct {
    arena: Allocator,
    text: []const u8,
    scanner: std.json.Scanner,
    deep_at: usize = 0,

    const Fail = std.json.Scanner.AllocError || error{TooDeep};

    fn fail(b: *Builder, err: anyerror, diag: ?*Diagnostic) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (diag) |d| {
            const at = if (err == error.TooDeep) b.deep_at else b.scanner.cursor;
            const pos = position(b.text, at);
            d.* = .{
                .kind = if (err == error.TooDeep) .too_deep else .syntax,
                .line = pos.line,
                .column = pos.column,
            };
        }
        return error.InvalidJson;
    }

    /// Where the next token starts.
    fn start(b: *const Builder) usize {
        var i = b.scanner.cursor;
        while (i < b.text.len) : (i += 1) switch (b.text[i]) {
            ' ', '\t', '\r', '\n', ',', ':' => {},
            else => break,
        };
        return i;
    }

    fn value(b: *Builder, depth: usize) Fail!Node {
        const at = b.start();
        return b.finish(try b.scanner.nextAlloc(b.arena, .alloc_always), at, depth);
    }

    fn finish(b: *Builder, token: std.json.Token, at: usize, depth: usize) Fail!Node {
        switch (token) {
            .null => return .{ .offset = at, .data = .null },
            .true => return .{ .offset = at, .data = .{ .bool = true } },
            .false => return .{ .offset = at, .data = .{ .bool = false } },
            .allocated_number => |s| return .{ .offset = at, .data = .{ .number = s } },
            .allocated_string => |s| return .{ .offset = at, .data = .{ .string = s } },
            .array_begin => {
                if (depth >= max_depth) {
                    b.deep_at = at;
                    return error.TooDeep;
                }
                var items: std.ArrayList(Node) = .empty;
                while (true) {
                    const item_at = b.start();
                    const next = try b.scanner.nextAlloc(b.arena, .alloc_always);
                    if (next == .array_end) break;
                    try items.append(b.arena, try b.finish(next, item_at, depth + 1));
                }
                return .{ .offset = at, .data = .{ .array = items.items } };
            },
            .object_begin => {
                if (depth >= max_depth) {
                    b.deep_at = at;
                    return error.TooDeep;
                }
                var fields_: std.ArrayList(Field) = .empty;
                while (true) {
                    const key_at = b.start();
                    const next = try b.scanner.nextAlloc(b.arena, .alloc_always);
                    const key = switch (next) {
                        .object_end => break,
                        .allocated_string => |s| s,
                        else => unreachable,
                    };
                    try fields_.append(
                        b.arena,
                        .{ .key = key, .offset = key_at, .value = try b.value(depth + 1) },
                    );
                }
                return .{ .offset = at, .data = .{ .object = fields_.items } };
            },
            else => unreachable,
        }
    }
};

const Mapper = struct {
    arena: Allocator,
    text: []const u8,
    diag: ?*Diagnostic,
    path: std.ArrayList(u8) = .empty,

    fn fail(m: *Mapper, kind: Diagnostic.Kind, at: usize, expected: []const u8) Error {
        if (m.diag) |d| {
            const pos = position(m.text, at);
            d.* = .{
                .kind = kind,
                .key = try m.arena.dupe(u8, m.path.items),
                .line = pos.line,
                .column = pos.column,
                .expected = expected,
            };
        }
        return error.InvalidJson;
    }

    fn pushKey(m: *Mapper, key: []const u8, quoted: bool) Error!usize {
        const len = m.path.items.len;
        if (len > 0) try m.path.append(m.arena, '.');
        if (quoted) {
            try m.path.append(m.arena, '"');
            try m.path.appendSlice(m.arena, key);
            try m.path.append(m.arena, '"');
        } else try m.path.appendSlice(m.arena, key);
        return len;
    }

    fn pushIndex(m: *Mapper, index: usize) Error!usize {
        const len = m.path.items.len;
        if (len > 0) try m.path.append(m.arena, '.');
        try m.path.print(m.arena, "{d}", .{index});
        return len;
    }

    fn pop(m: *Mapper, len: usize) void {
        m.path.shrinkRetainingCapacity(len);
    }

    /// Fails when `fields_[i]` repeats an earlier key of the same object.
    fn unique(m: *Mapper, fields_: []const Field, i: usize, quoted: bool) Error!void {
        for (fields_[0..i]) |f| if (std.mem.eql(u8, f.key, fields_[i].key)) {
            _ = try m.pushKey(fields_[i].key, quoted);
            return m.fail(.duplicate_key, fields_[i].offset, "");
        };
    }

    fn object(
        m: *Mapper,
        node: Node,
        at: usize,
        comptime expected: []const u8,
    ) Error![]const Field {
        return switch (node.data) {
            .object => |o| o,
            else => m.fail(.wrong_type, at, expected),
        };
    }

    /// `at` is where an error in this value is reported: its key, or the
    /// value itself for array elements and the root.
    fn value(m: *Mapper, comptime V: type, node: Node, at: usize, root: bool) Error!V {
        if (V == []const u8) return switch (node.data) {
            .string => |s| s,
            else => m.fail(.wrong_type, at, "a string"),
        };

        if (comptime reflect.isMap(V)) return m.map(V, node, at);
        if (comptime @typeInfo(V) == .@"struct" and @hasDecl(V, "cfg_string_map"))
            return m.stringMap(node, at);
        if (comptime @typeInfo(V) == .@"struct" and @hasDecl(V, "cfg_raw_object")) {
            const fields_ = try m.object(node, at, "an object");
            return .{
                .object = (try m.raw(
                    .{ .offset = node.offset, .data = .{ .object = fields_ } },
                )).object,
            };
        }

        if (comptime isStringOrObject(V)) return switch (node.data) {
            .string => |s| .{ .string = s },
            .bool => |b| if (b) m.fail(.wrong_type, at, "a string, false or an object") else .off,
            .object => .{ .object = try m.value(V.cfg_string_or_object, node, at, false) },
            else => m.fail(.wrong_type, at, "a string, false or an object"),
        };

        switch (@typeInfo(V)) {
            .bool => return switch (node.data) {
                .bool => |b| b,
                else => m.fail(.wrong_type, at, "true or false"),
            },
            .int => {
                const s = switch (node.data) {
                    .number => |s| s,
                    else => return m.fail(.wrong_type, at, "an integer"),
                };
                return std.fmt.parseInt(V, s, 10) catch |err| switch (err) {
                    error.InvalidCharacter => m.fail(.wrong_type, at, "an integer"),
                    error.Overflow => m.fail(
                        .out_of_range,
                        at,
                        comptime std.fmt.comptimePrint(
                            "an integer from {d} to {d}",
                            .{ std.math.minInt(V), std.math.maxInt(V) },
                        ),
                    ),
                };
            },
            .float => {
                const s = switch (node.data) {
                    .number => |s| s,
                    else => return m.fail(.wrong_type, at, "a number"),
                };
                const f = std.fmt.parseFloat(V, s) catch return m.fail(.wrong_type, at, "a number");
                if (!std.math.isFinite(f)) return m.fail(.out_of_range, at, "a finite number");
                return f;
            },
            .@"enum" => {
                const choices = comptime enumChoices(V);
                const s = switch (node.data) {
                    .string => |s| s,
                    else => return m.fail(.wrong_type, at, choices),
                };
                return std.meta.stringToEnum(V, s) orelse m.fail(.wrong_type, at, choices);
            },
            .optional => |o| return switch (node.data) {
                .null => null,
                else => try m.value(o.child, node, at, false),
            },
            .pointer => |p| {
                if (p.size != .slice or V != []const p.child)
                    @compileError("cfg.json: unsupported type " ++ @typeName(V));
                const items = switch (node.data) {
                    .array => |a| a,
                    else => return m.fail(.wrong_type, at, "an array"),
                };
                const out = try m.arena.alloc(p.child, items.len);
                for (items, out, 0..) |item, *slot, i| {
                    const len = try m.pushIndex(i);
                    slot.* = try m.value(p.child, item, item.offset, false);
                    m.pop(len);
                }
                return out;
            },
            .@"struct" => return m.structure(V, node, at, root),
            else => @compileError("cfg.json: unsupported type " ++ @typeName(V)),
        }
    }

    fn structure(m: *Mapper, comptime V: type, node: Node, at: usize, root: bool) Error!V {
        const fields_ = try m.object(node, at, "an object");
        const info = comptime reflect.fields(V);
        var result: V = undefined;
        var seen: [info.len]bool = @splat(false);
        next: for (fields_, 0..) |f, i| {
            try m.unique(fields_, i, false);
            inline for (info, 0..) |fi, n| if (std.mem.eql(u8, f.key, fi.name)) {
                const len = try m.pushKey(f.key, false);
                @field(result, fi.name) = try m.value(fi.type, f.value, f.offset, false);
                m.pop(len);
                seen[n] = true;
                continue :next;
            };
            if (root and std.mem.eql(u8, f.key, "$schema")) {
                if (f.value.data == .string) continue;
                _ = try m.pushKey(f.key, false);
                return m.fail(.wrong_type, f.offset, "a string");
            }
            _ = try m.pushKey(f.key, false);
            return m.fail(.unknown_key, f.offset, "");
        }

        inline for (info, 0..) |fi, n| if (!seen[n]) {
            if (fi.default_value_ptr) |p| {
                @field(result, fi.name) = @as(*const fi.type, @ptrCast(@alignCast(p))).*;
            } else if (@typeInfo(fi.type) == .optional) {
                @field(result, fi.name) = null;
            } else {
                const len = try m.pushKey(fi.name, false);
                defer m.pop(len);
                return m.fail(.missing_key, at, "");
            }
        };

        return result;
    }

    fn map(m: *Mapper, comptime V: type, node: Node, at: usize) Error!V {
        const fields_ = try m.object(node, at, "an object");
        const entries = try m.arena.alloc(V.Entry, fields_.len);
        for (fields_, entries, 0..) |f, *e, i| {
            try m.unique(fields_, i, true);
            const len = try m.pushKey(f.key, true);
            if (!validName(f.key)) return m.fail(.invalid_name, f.offset, "");
            e.* = .{
                .name = f.key,
                .value = try m.value(V.cfg_map_value, f.value, f.offset, false),
            };
            m.pop(len);
        }
        return .{ .entries = entries };
    }

    fn stringMap(m: *Mapper, node: Node, at: usize) Error!StringMap {
        const fields_ = try m.object(node, at, "an object of strings");
        const entries = try m.arena.alloc(StringMap.Entry, fields_.len);
        for (fields_, entries, 0..) |f, *e, i| {
            try m.unique(fields_, i, true);
            const len = try m.pushKey(f.key, true);
            if (!validName(f.key)) return m.fail(.invalid_name, f.offset, "");
            e.* = .{ .name = f.key, .value = try m.value([]const u8, f.value, f.offset, false) };
            m.pop(len);
        }
        return .{ .entries = entries };
    }

    fn raw(m: *Mapper, node: Node) Error!std.json.Value {
        switch (node.data) {
            .null => return .null,
            .bool => |b| return .{ .bool = b },
            .number => |s| return std.json.Value.parseFromNumberSlice(s),
            .string => |s| return .{ .string = s },
            .array => |items| {
                var out: std.json.Array = .init(m.arena);
                try out.ensureTotalCapacityPrecise(items.len);
                for (items, 0..) |item, i| {
                    const len = try m.pushIndex(i);
                    out.appendAssumeCapacity(try m.raw(item));
                    m.pop(len);
                }
                return .{ .array = out };
            },
            .object => |fields_| {
                var out: std.json.ObjectMap = .empty;
                try out.ensureTotalCapacity(m.arena, fields_.len);
                for (fields_) |f| {
                    const len = try m.pushKey(f.key, false);
                    const slot = out.getOrPutAssumeCapacity(f.key);
                    if (slot.found_existing) return m.fail(.duplicate_key, f.offset, "");
                    slot.value_ptr.* = try m.raw(f.value);
                    m.pop(len);
                }
                return .{ .object = out };
            },
        }
    }
};

/// Map entry names: non-empty, no `"` (the key-path quote) and no control bytes.
fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (c == '"' or c < 0x20 or c == 0x7f) return false;
    return true;
}

fn enumChoices(comptime E: type) []const u8 {
    comptime {
        var s: []const u8 = "one of";
        for (std.meta.fieldNames(E), 0..) |name, i| s = s ++ (if (i == 0) " " else ", ") ++ name;
        return s;
    }
}
