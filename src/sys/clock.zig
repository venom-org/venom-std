//! Clocks: the monotonic one for deadlines and intervals, the wall clock for
//! timestamps. clock_gettime cannot fail for these clock ids.

const std = @import("std");
const c = @import("posix.zig").c;

/// Milliseconds on the monotonic clock. Only differences mean anything.
pub fn monotonicMs() i64 {
    return ms(read(c.CLOCK.MONOTONIC));
}

/// Milliseconds since the Unix epoch.
pub fn realtimeMs() i64 {
    return ms(read(c.CLOCK.REALTIME));
}

/// Seconds since the Unix epoch.
pub fn realtimeSeconds() i64 {
    return @intCast(read(c.CLOCK.REALTIME).sec);
}

fn read(id: @TypeOf(c.CLOCK.MONOTONIC)) c.timespec {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(id, &ts) != 0) unreachable;
    return ts;
}

fn ms(ts: c.timespec) i64 {
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

test "clocks: monotonic never goes back, wall clock agrees with itself" {
    const first = monotonicMs();
    try std.testing.expect(monotonicMs() >= first);
    const seconds = realtimeSeconds();
    const millis = realtimeMs();
    try std.testing.expect(seconds > 1_600_000_000);
    try std.testing.expect(@divFloor(millis, 1000) - seconds <= 1);
}
