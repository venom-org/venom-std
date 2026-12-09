//! Typed reads of members of a parsed JSON value. Each returns null when the
//! value is not an object, the member is absent, or it has another type, so
//! reads chain without checks: `json.str(json.get(item, "data"), "name")`.
//! Validation belongs to the verb schema, not here. `omitNull` is the other
//! direction: JSON as the protocol writes it.

const std = @import("std");
const Value = std.json.Value;

/// `value` as JSON without its null optional fields, allocated in `a`: an
/// absent key and a null value read the same to a client. The caller owns it.
pub fn omitNull(a: std.mem.Allocator, value: anytype) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

/// The member `key` of an object.
pub fn get(value: ?Value, key: []const u8) ?Value {
    const v = value orelse return null;
    return if (v == .object) v.object.get(key) else null;
}

/// A string member.
pub fn str(value: ?Value, key: []const u8) ?[]const u8 {
    const v = get(value, key) orelse return null;
    return if (v == .string) v.string else null;
}

/// An integer member.
pub fn int(value: ?Value, key: []const u8) ?i64 {
    const v = get(value, key) orelse return null;
    return if (v == .integer) v.integer else null;
}

/// A boolean member; false when absent or not a boolean.
pub fn flag(value: ?Value, key: []const u8) bool {
    const v = get(value, key) orelse return false;
    return v == .bool and v.bool;
}

test "json: member reads by type" {
    const t = std.testing;
    const parsed = try std.json.parseFromSlice(
        Value,
        t.allocator,
        "{\"s\":\"x\",\"i\":-3,\"b\":true,\"o\":{\"s\":\"y\"},\"n\":null}",
        .{},
    );
    defer parsed.deinit();
    const v = parsed.value;
    try t.expectEqualStrings("x", str(v, "s").?);
    try t.expectEqualStrings("y", str(get(v, "o"), "s").?);
    try t.expectEqual(@as(?i64, -3), int(v, "i"));
    try t.expect(flag(v, "b"));
    // Absent, mistyped, or not an object: null (false for flags).
    try t.expectEqual(@as(?[]const u8, null), str(v, "i"));
    try t.expectEqual(@as(?i64, null), int(v, "missing"));
    try t.expect(!flag(v, "s"));
    try t.expect(get(v, "n").? == .null);
    try t.expect(get(get(v, "s"), "s") == null);
    try t.expectEqual(@as(?[]const u8, null), str(null, "s"));
}
