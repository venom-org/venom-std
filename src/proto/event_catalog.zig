//! The event publisher catalog. Closed payload shapes enforce required and
//! forbidden fields; products may extend Log.catalog with their own additions.

const s = @import("schema.zig");
const exit: s.Type = .{ .kind = .integer, .min = 0, .max = 255 };

const pane = s.field("pane", s.string, true);
const command = s.field("command", s.string, true);
const reason = s.field("reason", s.string, true);
const code = s.field("exit_code", exit, false);

const records: s.Type = .{ .kind = .array, .items = &.{ .kind = .object, .fields = &.{
    s.field("id", s.string, true),
    s.field(
        "state",
        .{ .kind = .string, .choices = &.{ "idle", "working", "done", "blocked", "error" } },
        true,
    ),
    s.field("kind", s.string, false),
    s.field("app", s.string, false),
    s.field("title", s.string, false),
    s.field("msg", s.string, false),
    s.field("progress", .{ .kind = .integer, .min = 0, .max = 100 }, false),
} } };

pub const Entry = struct {
    name: []const u8,
    resource_kind: []const u8,
    fields: []const s.Field,
    /// Every subscriber gets the event, whatever its read scopes (a theme
    /// change, say, that every program follows). A `resources` filter that
    /// names the event's resource still needs read on it.
    public: bool = false,
};

pub const entries = [_]Entry{
    .{
        .name = "config.changed",
        .resource_kind = "config",
        .fields = &.{s.field("restart_required", s.boolean, true)},
    },
    .{
        .name = "config.reloaded",
        .resource_kind = "config",
        .fields = &.{s.field("restart_required", s.boolean, true)},
    },
    .{
        .name = "pane.created",
        .resource_kind = "pane",
        .fields = &.{ pane, s.field("session", s.string, true) },
    },
    .{
        .name = "pane.title_changed",
        .resource_kind = "pane",
        .fields = &.{ pane, s.field("title", s.string, true) },
    },
    .{ .name = "pane.exited", .resource_kind = "pane", .fields = &.{ pane, code } },
    .{ .name = "pane.removed", .resource_kind = "pane", .fields = &.{pane} },
    .{
        .name = "program.status_changed",
        .resource_kind = "pane",
        .fields = &.{ pane, reason, s.field("records", records, true) },
    },
    // The shell's untrusted command line from OSC 133 C.
    .{
        .name = "command.started",
        .resource_kind = "pane",
        .fields = &.{ pane, command, s.field("cmdline", s.string, false) },
    },
    .{
        .name = "command.finished",
        .resource_kind = "pane",
        .fields = &.{ pane, command, reason, code },
    },
};
