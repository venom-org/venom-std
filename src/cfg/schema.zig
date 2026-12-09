//! JSON Schema of a config type, for `config schema`, and the comptime checks
//! on the annotations (`FieldPolicy`) it carries. Built from the type and its
//! policies: no layers and no store state.

const std = @import("std");
const proto = @import("proto");
const FieldPolicy = @import("root.zig").FieldPolicy;
const reflect = @import("reflect.zig");
const fields = reflect.fields;
const join = reflect.join;
const isMap = reflect.isMap;
const isTable = reflect.isTable;
const recursiveTypes = reflect.recursiveTypes;

/// The JSON Schema of `T` with `policies`; see `Store.schema`.
pub fn write(
    comptime T: type,
    comptime policies: []const FieldPolicy,
    a: std.mem.Allocator,
) ![]const u8 {
    return Generator(T, policies).document(a);
}

fn Generator(comptime T: type, comptime policies: []const FieldPolicy) type {
    return struct {
        /// JSON Schema of the config file. A struct type that holds itself
        /// (a split tree) is described once, under `$defs`, and referenced.
        pub fn document(a: std.mem.Allocator) ![]const u8 {
            var value = try schemaValue(T, a, "", null);
            const recursive = comptime recursiveTypes(T);
            if (recursive.len > 0) {
                var defs: std.json.Value = .{ .object = .empty };
                inline for (recursive) |R| try defs.object.put(
                    a,
                    comptime defName(T, R),
                    try schemaValue(R, a, "$defs", R),
                );
                try value.object.put(a, "$defs", defs);
            }
            return std.json.Stringify.valueAlloc(a, value, .{});
        }

        /// `def`: the recursive type whose `$defs` entry this is; every
        /// other use of a recursive type is a `$ref` to its entry.
        fn schemaValue(
            comptime V: type,
            a: std.mem.Allocator,
            comptime path: []const u8,
            comptime def: ?type,
        ) anyerror!std.json.Value {
            var value: std.json.Value = .{ .object = .empty };
            const obj = &value.object;
            const info = @typeInfo(V);
            const policy = comptime policyAt(path);
            const by_ref = comptime isTable(V) and def != V and for (recursiveTypes(T)) |R| {
                if (R == V) break true;
            } else false;
            if (comptime by_ref) {
                try obj.put(a, "$ref", .{ .string = "#/$defs/" ++ comptime defName(T, V) });
            } else if (comptime isMap(V)) {
                try obj.put(a, "type", .{ .string = "object" });
                try obj.put(
                    a,
                    "additionalProperties",
                    try schemaValue(V.cfg_map_value, a, join(path, "*"), null),
                );
            } else if (comptime @typeInfo(V) == .@"struct" and @hasDecl(V, "cfg_string_map")) {
                try obj.put(a, "type", .{ .string = "object" });
                var string: std.json.Value = .{ .object = .empty };
                try string.object.put(a, "type", .{ .string = "string" });
                try obj.put(a, "additionalProperties", string);
            } else if (comptime @typeInfo(V) == .@"struct" and @hasDecl(V, "cfg_raw_object")) {
                try obj.put(a, "type", .{ .string = "object" });
            } else if (comptime reflect.isChoice(V)) {
                var variants: std.json.Value = .{ .array = .init(a) };
                var string: std.json.Value = .{ .object = .empty };
                try string.object.put(a, "type", .{ .string = "string" });
                try variants.array.append(string);
                var off: std.json.Value = .{ .object = .empty };
                try off.object.put(a, "const", .{ .bool = false });
                try variants.array.append(off);
                try variants.array.append(try schemaValue(V.cfg_string_or_object, a, path, null));
                try obj.put(a, "anyOf", variants);
            } else switch (info) {
                .@"struct" => {
                    try obj.put(a, "type", .{ .string = "object" });
                    try obj.put(a, "additionalProperties", .{ .bool = false });
                    var properties: std.json.Value = .{ .object = .empty };
                    var required: std.json.Value = .{ .array = .init(a) };
                    inline for (comptime fields(V)) |f| {
                        var property = try schemaValue(f.type, a, join(path, f.name), null);
                        if (comptime f.default_value_ptr != null and
                            !hasSecret(join(path, f.name)))
                        {
                            const default: *const f.type = @ptrCast(
                                @alignCast(f.default_value_ptr.?),
                            );
                            const encoded = try proto.json.omitNull(a, default.*);
                            try property.object.put(
                                a,
                                "default",
                                try std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{}),
                            );
                        }
                        // Beside the default, whatever the type: not inside `anyOf` or `items`.
                        if (comptime policyAt(
                            join(path, f.name),
                        )) |p| if (p.description) |text| try property.object.put(
                            a,
                            "description",
                            .{ .string = text },
                        );
                        try properties.object.put(a, f.name, property);
                        if (f.default_value_ptr == null)
                            try required.array.append(.{ .string = f.name });
                    }
                    try obj.put(a, "properties", properties);
                    try obj.put(a, "required", required);
                },
                .bool => try obj.put(a, "type", .{ .string = "boolean" }),
                .int => |i| {
                    try obj.put(a, "type", .{ .string = "integer" });
                    try obj.put(
                        a,
                        "minimum",
                        .{ .integer = @max(std.math.minInt(V), -9007199254740991) },
                    );
                    try obj.put(
                        a,
                        "maximum",
                        .{ .integer = @min(std.math.maxInt(V), 9007199254740991) },
                    );
                    _ = i;
                },
                .float => try obj.put(a, "type", .{ .string = "number" }),
                .@"enum" => |e| {
                    try obj.put(a, "type", .{ .string = "string" });
                    var choices: std.json.Value = .{ .array = .init(a) };
                    inline for (e.field_names) |name| try choices.array.append(.{ .string = name });
                    try obj.put(a, "enum", choices);
                },
                .pointer => |p| {
                    if (p.size != .slice) @compileError("cfg: only slices are supported in config");
                    if (p.child == u8) try obj.put(a, "type", .{ .string = "string" }) else {
                        try obj.put(a, "type", .{ .string = "array" });
                        try obj.put(a, "items", try schemaValue(p.child, a, path, null));
                    }
                },
                .optional => |o| {
                    var variants: std.json.Value = .{ .array = .init(a) };
                    try variants.array.append(try schemaValue(o.child, a, path, null));
                    var null_type: std.json.Value = .{ .object = .empty };
                    try null_type.object.put(a, "type", .{ .string = "null" });
                    try variants.array.append(null_type);
                    try obj.put(a, "anyOf", variants);
                },
                else => @compileError(
                    "cfg: use structs, bools, JSON-safe numbers, enums, optional values and slices",
                ),
            }
            if (policy) |p| {
                if (comptime hasFlags(p)) {
                    try obj.put(a, "writeOnly", .{ .bool = p.secret });
                    try obj.put(a, "x-venom-secret", .{ .bool = p.secret });
                    try obj.put(a, "x-venom-restart-required", .{ .bool = p.restart });
                }
                // On the schema that holds the type, so inside `anyOf` and
                // `items`; an integer's bounds replace those of its type.
                switch (info) {
                    .int => {
                        if (p.minimum) |bound| try obj.put(
                            a,
                            "minimum",
                            .{ .integer = @intFromFloat(bound) },
                        );
                        if (p.maximum) |bound| try obj.put(
                            a,
                            "maximum",
                            .{ .integer = @intFromFloat(bound) },
                        );
                    },
                    .float => {
                        if (p.minimum) |bound| try obj.put(a, "minimum", .{ .float = bound });
                        if (p.maximum) |bound| try obj.put(a, "maximum", .{ .float = bound });
                    },
                    .pointer => |s| if (s.child == u8) {
                        if (p.pattern) |text| try obj.put(a, "pattern", .{ .string = text });
                        if (p.format) |text| try obj.put(a, "format", .{ .string = text });
                    },
                    else => {},
                }
            }
            return value;
        }

        fn policyAt(comptime path: []const u8) ?FieldPolicy {
            comptime {
                @setEvalBranchQuota(100_000);
                for (policies) |p| if (std.mem.eql(u8, p.key, path)) return p;
                return null;
            }
        }

        fn hasSecret(comptime path: []const u8) bool {
            for (policies) |p| if (p.secret and
                (std.mem.eql(
                    u8,
                    p.key,
                    path,
                ) or (std.mem.startsWith(
                    u8,
                    p.key,
                    path,
                ) and p.key.len > path.len and p.key[path.len] == '.'))) return true;
            return false;
        }
    };
}

fn annotates(p: FieldPolicy) bool {
    return p.description != null or
        p.pattern != null or
        p.format != null or
        p.minimum != null or
        p.maximum != null;
}

/// Annotations alone say nothing about the secret and restart flags: on a
/// table they would contradict a child's.
fn hasFlags(p: FieldPolicy) bool {
    return p.secret or p.restart or !annotates(p);
}

/// The `$defs` name of a recursive type: its unqualified name, made unique.
fn defName(comptime T: type, comptime V: type) []const u8 {
    comptime {
        const all = recursiveTypes(T);
        const full = @typeName(V);
        const short = if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| full[i + 1 ..] else full;
        var name: []const u8 = "";
        for (short) |c| name = name ++ [_]u8{if (std.ascii.isAlphanumeric(c) or
            c == '_') c else '_'};
        var clash = false;
        for (all) |o| if (o != V) {
            const of = @typeName(o);
            const os = if (std.mem.lastIndexOfScalar(u8, of, '.')) |i| of[i + 1 ..] else of;
            if (std.mem.eql(u8, os, short)) clash = true;
        };
        if (!clash) return name;
        for (all, 0..) |o, i| if (o == V) return std.fmt.comptimePrint("{s}_{d}", .{ name, i });
        unreachable;
    }
}

/// What `pattern`, `format` and the bounds apply to: the value of an optional,
/// the element of a list.
fn annotatedType(comptime V: type) type {
    return switch (@typeInfo(V)) {
        .optional => |o| annotatedType(o.child),
        .pointer => |s| if (s.size == .slice and s.child != u8) annotatedType(s.child) else V,
        else => V,
    };
}

pub fn checkAnnotations(comptime p: FieldPolicy, comptime FT: type) void {
    const V = annotatedType(FT);
    if (p.description) |text| if (text.len == 0) @compileError(
        "cfg: empty description on " ++ p.key,
    );
    if (p.pattern != null or p.format != null) {
        if (V != []const u8) @compileError("cfg: pattern and format need a string key: " ++ p.key);
        // The file holds a `secret:` reference, the caller sends the plaintext.
        if (p.secret) @compileError("cfg: pattern and format do not fit a secret key: " ++ p.key);
        if (p.pattern) |text| if (text.len == 0) @compileError("cfg: empty pattern on " ++ p.key);
        if (p.format) |text| if (text.len == 0) @compileError("cfg: empty format on " ++ p.key);
    }
    if (p.minimum == null and p.maximum == null) return;
    const lowest: f64, const highest: f64 = switch (@typeInfo(V)) {
        .int => .{
            @floatFromInt(@max(std.math.minInt(V), -9007199254740991)),
            @floatFromInt(@min(std.math.maxInt(V), 9007199254740991)),
        },
        .float => .{ -std.math.floatMax(f64), std.math.floatMax(f64) },
        else => @compileError("cfg: minimum and maximum need a numeric key: " ++ p.key),
    };
    for ([_]?f64{ p.minimum, p.maximum }) |bound| if (bound) |b| {
        if (!std.math.isFinite(b) or b < lowest or b > highest)
            @compileError("cfg: bound outside the type of " ++ p.key);
        if (@typeInfo(V) == .int and @floor(b) != b)
            @compileError("cfg: integer key with a fractional bound: " ++ p.key);
    };
    if (p.minimum != null and p.maximum != null and p.minimum.? > p.maximum.?)
        @compileError("cfg: minimum above maximum on " ++ p.key);
}
