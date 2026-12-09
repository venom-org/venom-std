//! Random bytes from the OS. getentropy is a CSPRNG on Linux and macOS.

const std = @import("std");

extern "c" fn getentropy(*anyopaque, usize) c_int;

/// Fills `buf`, at most 256 bytes (getentropy's limit).
pub fn bytes(buf: []u8) error{EntropyUnavailable}!void {
    std.debug.assert(buf.len <= 256);
    if (getentropy(buf.ptr, buf.len) != 0) return error.EntropyUnavailable;
}

/// A random (version 4) UUID in its 36-character lowercase text form.
pub fn uuid() error{EntropyUnavailable}![36]u8 {
    var raw: [16]u8 = undefined;
    try bytes(&raw);
    raw[6] = (raw[6] & 15) | 0x40;
    raw[8] = (raw[8] & 63) | 0x80;
    const hex = std.fmt.bytesToHex(raw, .lower);
    var text: [36]u8 = undefined;
    _ = std.fmt.bufPrint(
        &text,
        "{s}-{s}-{s}-{s}-{s}",
        .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] },
    ) catch unreachable;
    return text;
}

test "uuid: version 4 text, different every time" {
    const a = try uuid();
    const b = try uuid();
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    for (a, 0..) |ch, i| switch (i) {
        8, 13, 18, 23 => try std.testing.expectEqual('-', ch),
        else => try std.testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f')),
    };
    try std.testing.expectEqual('4', a[14]);
    try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", a[19]) != null);
}
