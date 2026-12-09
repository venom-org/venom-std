//! sys: POSIX helpers that are not protocol: files, clocks and process
//! identity. A leaf module: it imports nothing from venom-std, so every other
//! module may import it. libc is linked; Linux and macOS are supported.

pub const c = @import("posix.zig").c;
pub const is_linux = @import("posix.zig").is_linux;
pub const close = @import("posix.zig").close;
pub const poll = @import("posix.zig").poll;
pub const fs = @import("fs.zig");
pub const clock = @import("clock.zig");
pub const random = @import("random.zig");
pub const process = @import("process.zig");

test {
    _ = @import("posix.zig");
    _ = @import("fs.zig");
    _ = @import("clock.zig");
    _ = @import("random.zig");
    _ = @import("process.zig");
}
