//! The app side of a multiplexer: a program running in a pane finds the
//! server from its environment and calls verbs about itself. It reads its own
//! pane, sets its tags and attention, names the keys it reads for the key
//! line, reads the theme and follows its changes, posts a notification about
//! itself, opens a popup of its own and feature-tests verbs by name.
//!
//! It speaks the wire protocol through `proto.Client`. It draws nothing and
//! has no event loop: calls block until their answer (at most `timeout_ms`),
//! and the program polls `fd()` and calls `read` for events it watches.
//! Outside a pane `detect` returns null and nothing else is needed.
//!
//!     var host = try term.Host.init(gpa, io, env, .{});
//!     defer host.deinit();
//!     var vx = try app.App.detect(gpa, environ, .{ .name = "notes" });
//!     defer if (vx) |*v| v.deinit();
//!     if (vx) |*v| {
//!         try v.setTags(&.{.{ .key = "app", .value = "notes" }}, &.{});
//!         try v.hints(&.{.{ .key = "ctrl+s", .label = "save" }});
//!         try v.watch(&.{"theme.changed"});
//!     }
//!     while (true) {
//!         try draw(&host.surface);
//!         try host.present();
//!         if (vx) |*v| while (try v.read(0)) |event| {
//!             defer event.deinit();
//!             if (std.mem.eql(u8, event.type, "theme.changed")) try retheme(v);
//!         };
//!         const event = (try host.next(50)) orelse continue;
//!         ...
//!     }

const std = @import("std");
const proto = @import("proto");
const Value = std.json.Value;

pub const Options = struct {
    /// The app's name, sent in hello.
    name: []const u8,
    version: []const u8 = "0.0.0",
    /// The server's tool name: its socket and the `<TOOL>_SOCKET`,
    /// `<TOOL>_PANE` and `<TOOL>_TOKEN` variables.
    tool: []const u8 = "venomx",
    /// How long hello and each call wait for their answer.
    timeout_ms: i32 = 5000,
};

pub const Tag = struct { key: []const u8, value: []const u8 };
pub const Hint = struct { key: []const u8, label: []const u8, short: ?[]const u8 = null };
pub const Level = enum { info, warn, urgent };

/// `notify.post` about the app's own pane.
pub const Post = struct {
    summary: []const u8,
    body: ?[]const u8 = null,
    urgency: ?enum { low, normal } = null,
    style: ?enum { accent, ok, warn, @"error" } = null,
    ttl_ms: ?u32 = null,
    /// A later post with the same tag replaces this one.
    tag: ?[]const u8 = null,
};

/// `pane.popup`. Placement fields left null take the server's defaults.
pub const Popup = struct {
    argv: []const []const u8,
    /// A screen ticket, when the app has one.
    ticket: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    preset: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    anchor: ?[]const u8 = null,
    tags: ?[]const Tag = null,
};

/// A call's answer: the server's `ok` value, valid until deinit.
pub const Result = struct {
    response: proto.Response,
    value: Value,

    pub fn deinit(self: *Result) void {
        self.response.deinit();
    }

    /// A string field of the value, such as `pane` or `id`.
    pub fn string(self: Result, key: []const u8) ?[]const u8 {
        return proto.json.str(self.value, key);
    }
};

/// One event the app watches: `{seq, ts, source, type, data}`.
pub const Event = struct {
    parsed: std.json.Parsed(Value),
    type: []const u8,
    data: Value,

    pub fn deinit(self: Event) void {
        self.parsed.deinit();
    }
};

pub const App = struct {
    gpa: std.mem.Allocator,
    client: proto.Client,
    /// The app's own pane ID, from `<TOOL>_PANE`.
    pane: []u8,
    timeout_ms: i32,
    next_id: i64 = 1,
    /// The `events` request, while one follows.
    events_id: ?i64 = null,
    /// Event lines that arrived during a call, oldest first.
    queued: std.ArrayList([]u8) = .empty,
    listing: ?std.json.Parsed(proto.listing.Listing) = null,
    failure_buf: [128]u8 = undefined,
    failure_len: usize = 0,

    /// Connect when the program runs in a pane (`<TOOL>_PANE` is set and the
    /// server answers); null otherwise. The token comes from `<TOOL>_TOKEN`.
    pub fn detect(gpa: std.mem.Allocator, environ: std.process.Environ, options: Options) !?App {
        var key: [48]u8 = undefined;
        const pane = environ.getPosix(
            try @import("xdg").envKey(&key, options.tool, "_PANE"),
        ) orelse return null;
        if (pane.len == 0) return null;
        var client = proto.Client.connect(gpa, .{
            .tool = options.tool,
            .path = .{ .environ = environ },
            .hello = .{ .identity = .{ .name = options.name, .version = options.version } },
        }, .{ .timeout_ms = options.timeout_ms }) catch |err|
            return if (err == error.NotRunning) null else err;
        errdefer client.deinit();
        return try init(gpa, client, pane, options.timeout_ms);
    }

    /// Wrap a client that has finished hello. Takes ownership of it.
    pub fn init(
        gpa: std.mem.Allocator,
        client: proto.Client,
        pane: []const u8,
        timeout_ms: i32,
    ) !App {
        return .{
            .gpa = gpa,
            .client = client,
            .pane = try gpa.dupe(u8, pane),
            .timeout_ms = timeout_ms,
        };
    }

    pub fn deinit(self: *App) void {
        for (self.queued.items) |line| self.gpa.free(line);
        self.queued.deinit(self.gpa);
        if (self.listing) |l| l.deinit();
        self.gpa.free(self.pane);
        self.client.deinit();
        self.* = undefined;
    }

    /// The socket, to poll for input next to the terminal's.
    pub fn fd(self: *const App) std.posix.fd_t {
        return self.client.connection.fd;
    }

    /// True when `read(0)` has an event without touching the socket.
    pub fn pending(self: *const App) bool {
        return self.queued.items.len > 0;
    }

    /// The error code of the last refused call (`denied.write`, ...).
    pub fn lastError(self: *const App) []const u8 {
        return self.failure_buf[0..self.failure_len];
    }

    /// Call any verb and wait for its answer. A refusal is error.Refused,
    /// with its code in `lastError`.
    pub fn call(self: *App, verb: []const u8, params: anytype) !Result {
        const id = self.next_id;
        self.next_id += 1;
        var events: Events = .{ .app = self };
        var r = try self.client.call(
            id,
            verb,
            params,
            .{ .timeout_ms = self.timeout_ms, .other = .init(&events) },
        );
        switch (r.body) {
            .ok => |v| {
                errdefer r.deinit();
                try self.drain();
                return .{ .response = r, .value = v };
            },
            .@"error" => |e| {
                self.failure_len = @min(e.code.len, self.failure_buf.len);
                @memcpy(self.failure_buf[0..self.failure_len], e.code[0..self.failure_len]);
                r.deinit();
                try self.drain();
                return error.Refused;
            },
            .item => unreachable,
        }
    }

    fn callVoid(self: *App, verb: []const u8, params: anytype) !void {
        var r = try self.call(verb, params);
        r.deinit();
    }

    /// The app's own pane (`pane.get`): its tags, layer, size and the
    /// screens viewing it.
    pub fn paneInfo(self: *App) !Result {
        return self.call("pane.get", .{ .pane = self.pane });
    }

    /// Add or replace tags on the own pane, after removing `unset`.
    pub fn setTags(self: *App, set: []const Tag, unset: []const []const u8) !void {
        try self.callVoid("pane.tag", .{ .pane = self.pane, .set = set, .unset = unset });
    }

    pub fn setAttention(self: *App, level: Level, reason: []const u8) !void {
        try self.callVoid(
            "pane.attention",
            .{ .pane = self.pane, .level = level, .reason = reason },
        );
    }

    pub fn clearAttention(self: *App) !void {
        try self.callVoid("pane.attention", .{ .pane = self.pane, .clear = true });
    }

    /// Name the keys the app reads itself, for the key line while its pane
    /// has focus. Replaces earlier hints; an empty list clears them.
    pub fn hints(self: *App, list: []const Hint) !void {
        try self.callVoid("keys.hint", .{ .pane = self.pane, .hints = list });
    }

    /// The theme as a screen showing the own pane paints it (`theme.get`);
    /// while no screen shows it, as the server's default screen does.
    /// `watch(&.{"theme.changed"})` says when to read it again.
    pub fn theme(self: *App) !Result {
        return self.call("theme.get", .{ .from_pane = self.pane }) catch |err| {
            if (err != error.Refused or !std.mem.eql(u8, self.lastError(), "not_found.viewer"))
                return err;
            return self.call("theme.get", .{});
        };
    }

    /// Post a notification about the own pane. Its value holds the `id`.
    pub fn notify(self: *App, post: Post) !Result {
        return self.call("notify.post", post);
    }

    /// Open a popup of the app's own. Its value holds the new `pane`.
    pub fn popup(self: *App, options: Popup) !Result {
        return self.call("pane.popup", options);
    }

    /// Follow events of these types (`theme.changed`, `pane.*`, ...); `read`
    /// returns them. Replaces nothing: call it once.
    pub fn watch(self: *App, types: []const []const u8) !void {
        if (self.events_id != null) return error.AlreadyWatching;
        const id = self.next_id;
        self.next_id += 1;
        try self.client.request(id, "events", .{ .after = "", .types = types, .follow = true });
        try self.client.connection.flush();
        self.events_id = id;
    }

    /// The next watched event, waiting at most timeout_ms (0: only what is
    /// there). error.EventsEnded when the server ends the stream; `watch`
    /// again to resume.
    pub fn read(self: *App, timeout_ms: i32) !?Event {
        if (self.queued.items.len > 0) {
            const line = self.queued.orderedRemove(0);
            defer self.gpa.free(line);
            return try self.toEvent(line);
        }
        const deadline = proto.os.nowMs() + timeout_ms;
        while (true) {
            const msg = try self.client.receive(remaining(deadline)) orelse {
                if (proto.os.nowMs() >= deadline) return null;
                continue;
            };
            if (msg != .ndjson) return error.InvalidResponse;
            var r = try proto.Response.parse(self.gpa, msg.ndjson);
            defer r.deinit();
            const events = self.events_id orelse continue;
            if (r.id == null or r.id.? != .integer or r.id.?.integer != events) continue;
            if (r.final()) {
                self.events_id = null;
                return error.EventsEnded;
            }
            if (eventOf(r.body.item)) |_| return try self.toEvent(msg.ndjson);
        }
    }

    /// Whether the server has this verb, from its protocol listing (asked
    /// once, then kept).
    pub fn has(self: *App, verb: []const u8) !bool {
        return (try self.protocol()).hasVerb(verb);
    }

    /// The server's verbs, events and hello caps by group (`protocol.get`).
    pub fn protocol(self: *App) !proto.listing.Listing {
        if (self.listing) |l| return l.value;
        var r = try self.call("protocol.get", .{});
        defer r.deinit();
        self.listing = try std.json.parseFromValue(
            proto.listing.Listing,
            self.gpa,
            r.value,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        );
        return self.listing.?.value;
    }

    /// Keep an item of the events stream that arrives during a call.
    fn keepEvent(self: *App, r: *const proto.Response, line: []const u8) !void {
        const events = self.events_id orelse return;
        if (r.id == null or r.id.? != .integer or r.id.?.integer != events) return;
        if (r.final()) {
            self.events_id = null;
            return;
        }
        if (eventOf(r.body.item) == null) return;
        const copy = try self.gpa.dupe(u8, line);
        errdefer self.gpa.free(copy);
        try self.queued.append(self.gpa, copy);
    }

    /// Queue whatever complete messages are already buffered, so a program
    /// that polls the socket does not miss them.
    fn drain(self: *App) !void {
        if (self.events_id == null) return;
        while (try self.client.connection.next()) |msg| {
            if (msg != .ndjson) return error.InvalidResponse;
            var r = proto.Response.parse(self.gpa, msg.ndjson) catch continue;
            defer r.deinit();
            try self.keepEvent(&r, msg.ndjson);
        }
    }

    fn toEvent(self: *App, line: []const u8) !Event {
        const parsed = try std.json.parseFromSlice(
            Value,
            self.gpa,
            line,
            .{ .allocate = .alloc_always },
        );
        errdefer parsed.deinit();
        const item = parsed.value.object.get("item") orelse return error.InvalidResponse;
        const e = eventOf(item) orelse return error.InvalidResponse;
        return .{ .parsed = parsed, .type = e.type, .data = e.data };
    }
};

/// Hands the events that arrive during a call back to the app.
const Events = struct {
    app: *App,

    pub fn other(self: *Events, r: *const proto.Response, line: []const u8) anyerror!void {
        try self.app.keepEvent(r, line);
    }
};

/// The type and data of an event item; null for the stream's own items
/// (`stream.*`, `state.*`) and anything malformed.
fn eventOf(item: Value) ?struct { type: []const u8, data: Value } {
    if (item != .object) return null;
    const t = item.object.get("type") orelse return null;
    if (t != .string) return null;
    if (std.mem.startsWith(u8, t.string, "stream.") or std.mem.startsWith(u8, t.string, "state."))
        return null;
    return .{ .type = t.string, .data = item.object.get("data") orelse .null };
}

fn remaining(deadline: i64) i32 {
    return @intCast(std.math.clamp(deadline - proto.os.nowMs(), 0, std.math.maxInt(i32)));
}

test {
    _ = @import("tests.zig");
}
