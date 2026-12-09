//! Comptime walks over a config type: its fields, which values are tables,
//! maps or leaves, the types it reaches, and the field at a comptime key path.
//! No key grammar (`key.zig`) and no JSON: the store, the schema and the JSON
//! reader all build on this file, which imports only `std`.

const std = @import("std");

pub const FieldInfo = struct { name: []const u8, type: type, default_value_ptr: ?*const anyopaque };

pub fn fields(comptime T: type) [@typeInfo(T).@"struct".field_names.len]FieldInfo {
    const info = @typeInfo(T).@"struct";
    var result: [info.field_names.len]FieldInfo = undefined;
    for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, i| {
        result[i] = .{
            .name = name,
            .type = FT,
            .default_value_ptr = attrs.default_value_ptr,
        };
    }
    return result;
}

pub fn join(comptime path: []const u8, comptime field: []const u8) []const u8 {
    return if (path.len == 0) field else path ++ "." ++ field;
}

pub fn isMap(comptime V: type) bool {
    return @typeInfo(V) == .@"struct" and @hasDecl(V, "cfg_map_value");
}

/// `StringMap` and `RawObject`: structs that are one leaf value.
pub fn isLeafStruct(comptime V: type) bool {
    return @typeInfo(V) == .@"struct" and
        (@hasDecl(V, "cfg_string_map") or @hasDecl(V, "cfg_raw_object"));
}

/// A struct whose fields the store walks key by key.
pub fn isTable(comptime V: type) bool {
    return @typeInfo(V) == .@"struct" and !isMap(V) and !isLeafStruct(V);
}

/// `StringOrObject(O)`: a string, `false` or an `O`.
pub fn isChoice(comptime V: type) bool {
    return @typeInfo(V) == .@"union" and @hasDecl(V, "cfg_string_or_object");
}

pub fn checkMaps(comptime V: type, comptime nested: bool, comptime seen: []const type) void {
    if (isMap(V)) {
        if (nested) @compileError("cfg: Map keys must be reached through struct fields only");
        return checkMaps(V.cfg_map_value, false, seen);
    }
    if (isChoice(V)) return checkMaps(V.cfg_string_or_object, true, seen);
    for (seen) |x| if (x == V) return;
    const next = seen ++ [_]type{V};
    switch (@typeInfo(V)) {
        .@"struct" => if (isTable(V)) for (fields(V)) |f| checkMaps(f.type, nested, next),
        .pointer => |p| if (p.size == .slice and p.child != u8) checkMaps(p.child, true, next),
        .optional => |o| checkMaps(o.child, true, next),
        else => {},
    }
}

pub fn hasMap(comptime V: type) bool {
    if (isMap(V)) return true;
    if (!isTable(V)) return false;
    for (fields(V)) |f| if (hasMap(f.type)) return true;
    return false;
}

/// The types a value of `V` holds directly.
fn innerTypes(comptime V: type) []const type {
    if (isMap(V)) return &.{V.cfg_map_value};
    if (isChoice(V)) return &.{V.cfg_string_or_object};
    return switch (@typeInfo(V)) {
        .@"struct" => if (isTable(V)) blk: {
            var out: []const type = &.{};
            for (fields(V)) |f| out = out ++ [_]type{f.type};
            break :blk out;
        } else &.{},
        .pointer => |p| if (p.size == .slice and p.child != u8) &.{p.child} else &.{},
        .optional => |o| &.{o.child},
        else => &.{},
    };
}

/// Every type a value of `V` can hold, at any depth.
pub fn reachable(comptime V: type) []const type {
    comptime {
        var out: []const type = &.{};
        var todo: []const type = &.{V};
        while (todo.len > 0) {
            const x = todo[0];
            todo = todo[1..];
            next: for (innerTypes(x)) |c| {
                for (out) |o| if (o == c) continue :next;
                out = out ++ [_]type{c};
                todo = todo ++ [_]type{c};
            }
        }
        return out;
    }
}

/// The struct types under `T` that hold themselves (a split tree): config
/// schema describes each once, under `$defs`.
pub fn recursiveTypes(comptime T: type) []const type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const type = &.{};
        const all = [_]type{T} ++ reachable(T)[0..reachable(T).len].*;
        next: for (all) |x| {
            if (!isTable(x)) continue;
            for (out) |o| if (o == x) continue :next;
            for (reachable(x)) |y| if (y == x) {
                out = out ++ [_]type{x};
                continue :next;
            };
        }
        return out;
    }
}

/// Leaf value keys of T, as `config get` reports their sources.
pub fn leafPaths(comptime V: type, comptime path: []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        if (!isTable(V)) return &.{path};
        var out: []const []const u8 = &.{};
        for (fields(V)) |f| out = out ++ leafPaths(f.type, join(path, f.name));
        return out;
    }
}

pub fn hasField(comptime V: type, name: []const u8) bool {
    inline for (comptime fields(V)) |f| if (std.mem.eql(u8, name, f.name)) return true;
    return false;
}

pub fn keyType(comptime T: type, comptime path: []const u8) type {
    @setEvalBranchQuota(100_000);
    if (isMap(T)) @compileError("cfg: policies cannot address Map entries");
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    for (fields(T)) |f| if (std.mem.eql(u8, head, f.name))
        return if (dot) |d|
            keyType(f.type, path[d + 1 ..])
        else
            f.type;
    @compileError("cfg: policy names an unknown field");
}

pub fn fieldPtr(comptime T: type, ptr: *T, comptime path: []const u8) *keyType(T, path) {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.');
    const head = comptime path[0 .. dot orelse path.len];
    if (comptime dot == null) return &@field(ptr.*, head);
    return fieldPtr(@FieldType(T, head), &@field(ptr.*, head), path[dot.? + 1 ..]);
}

pub fn fieldAt(comptime T: type, value: T, comptime path: []const u8) keyType(T, path) {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.');
    const head = comptime path[0 .. dot orelse path.len];
    return if (comptime dot != null)
        fieldAt(@TypeOf(@field(value, head)), @field(value, head), path[dot.? + 1 ..])
    else
        @field(value, head);
}

pub fn validData(comptime T: type, value: T) bool {
    if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "cfg_raw_object")) return true;
    if (comptime isChoice(T)) return switch (value) {
        .string => |s| std.unicode.utf8ValidateSlice(s),
        .off => true,
        .object => |o| validData(T.cfg_string_or_object, o),
    };
    return switch (@typeInfo(T)) {
        .float => std.math.isFinite(value),
        .int => @as(i128, value) >= -9007199254740991 and @as(i128, value) <= 9007199254740991,
        .@"struct" => blk: {
            inline for (comptime fields(T)) |f| if (!validData(
                f.type,
                @field(value, f.name),
            )) break :blk false;
            break :blk true;
        },
        .optional => |o| if (value) |v| validData(o.child, v) else true,
        .pointer => |p| if (p.child == u8) std.unicode.utf8ValidateSlice(value) else blk: {
            for (value) |v| if (!validData(p.child, v)) break :blk false;
            break :blk true;
        },
        else => true,
    };
}
