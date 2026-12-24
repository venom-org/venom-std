//! CLI generation from a verb schema. Instantiate
//! `WithBootstrap(manifest.normalize(@import("verbs.zon")), examples, .{})`;
//! its parser/help are compiled from the same proto schema the daemon uses.

const std = @import("std");
const proto = @import("proto");
const s = proto.schema;
const Value = std.json.Value;
pub const manifest = @import("manifest.zig");
pub const runtime = @import("runtime.zig");
pub const mcp = @import("mcp.zig");
pub const shared = @import("shared.zig");
pub const docs = @import("docs.zig");
pub const completions = @import("completions.zig");
pub const skill = @import("skill.zig");
pub const doctor = @import("doctor.zig");
pub const screens = @import("screens.zig");
pub const digest = @import("digest.zig");
const generator = @import("generator.zig");
pub const Bootstrap = runtime.Bootstrap;
pub const Local = runtime.Local;
pub const RunOptions = runtime.Options;
/// The `protocol` / `protocol.get` result.
pub const Listing = proto.listing.Listing;

pub const Failure = struct {
    code: []const u8,
    message: []const u8,
    param: ?[]const u8 = null,
};

pub const Invocation = struct {
    json: bool = false,
    socket: ?[]const u8 = null,
    /// `--server`: a valid server name; never set together with `socket`.
    server: ?[]const u8 = null,
    help: bool = false,
    /// Wire name or a command group (for help).
    name: []const u8 = "",
    verb: ?*const s.Verb = null,
    params: Value = .{ .object = .empty },
    failure: ?Failure = null,
};

pub fn spelling(comptime name: []const u8) []const u8 {
    var out: [name.len]u8 = undefined;
    for (name, 0..) |ch, i| out[i] = switch (ch) {
        '.' => ' ',
        '_' => '-',
        else => ch,
    };
    return std.fmt.comptimePrint("{s}", .{out});
}

pub const WithBootstrap = generator.WithBootstrap;

/// Handlers for the standard remote bundle. Keep at a stable address and
/// pass `bindings()` to `proto.Dispatcher.init` with the product's own.
pub fn Standard(comptime G: type) type {
    return struct {
        show: skill.Show(G) = .{},
        install: skill.Install(G) = .{},
        doctor: doctor.Doctor = .{ .tool = G.schema.tool },

        pub const Options = struct {
            /// Hand-written SKILL.md notes (Markdown, no credentials).
            notes: []const u8 = "",
            /// The daemon user's absolute `$HOME`, for default skill roots.
            home: ?[]const u8 = null,
            checks: []const doctor.Check = &.{},
            /// The digest the daemon advertises in `hello.schema`
            /// (`G.digest`); doctor compares it with `client_schema`.
            schema: ?[]const u8 = null,
        };

        pub fn init(options: Options) @This() {
            return .{
                .show = .{ .notes = options.notes },
                .install = .{ .notes = options.notes, .home = options.home },
                .doctor = .{
                    .tool = G.schema.tool,
                    .checks = options.checks,
                    .schema = options.schema,
                },
            };
        }

        pub fn bindings(self: *@This()) [3]proto.Binding {
            return .{
                .{ .verb = "doctor", .handler = proto.VerbHandler.init(&self.doctor) },
                .{ .verb = "skill", .handler = proto.VerbHandler.init(&self.show) },
                .{ .verb = "skill.install", .handler = proto.VerbHandler.init(&self.install) },
            };
        }
    };
}

test {
    _ = @import("tests.zig");
    _ = @import("bootstrap_tests.zig");
    _ = @import("local_tests.zig");
    _ = @import("screens_tests.zig");
    _ = @import("mcp_tests.zig");
    _ = @import("guard_tests.zig");
    _ = @import("gen_tests.zig");
    _ = @import("digest_tests.zig");
}
