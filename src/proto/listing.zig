//! The protocol listing: what a server can do, by name. A client calls
//! `protocol.get` and feature-tests verbs, events and capabilities instead of
//! comparing versions. The Dispatcher serves the verb itself from its schema,
//! the server's hello options and its event types; the CLI prints the same
//! listing offline from the compiled schema.

const std = @import("std");
const s = @import("schema.zig");
const catalog = @import("event_catalog.zig");
const grant_verbs = @import("grant_verbs.zig");

pub const name = "protocol.get";

/// One group: the names up to the first `.` (`pane` for `pane.open`).
pub const Group = struct {
    name: []const u8,
    /// Full wire names, sorted.
    verbs: []const []const u8,
    /// Full event type names, sorted.
    events: []const []const u8,
    /// The public events of `events`, sorted: every subscriber gets them
    /// without read on their resource.
    public: []const []const u8 = &.{},
};

/// The `protocol.get` result. Parse it with `std.json.parseFromValue`.
pub const Listing = struct {
    tool: []const u8,
    version: []const u8,
    /// The complete-schema digest the server advertises in hello, if any.
    digest: ?[]const u8 = null,
    /// Capabilities the server can negotiate in hello.
    caps: []const []const u8,
    /// Sorted by name.
    groups: []const Group,

    pub fn group(self: Listing, group_name: []const u8) ?Group {
        for (self.groups) |g| if (std.mem.eql(u8, g.name, group_name)) return g;
        return null;
    }

    pub fn hasVerb(self: Listing, wire_name: []const u8) bool {
        const g = self.group(groupOf(wire_name)) orelse return false;
        for (g.verbs) |v| if (std.mem.eql(u8, v, wire_name)) return true;
        return false;
    }

    pub fn hasEvent(self: Listing, event: []const u8) bool {
        const g = self.group(groupOf(event)) orelse return false;
        for (g.events) |e| if (std.mem.eql(u8, e, event)) return true;
        return false;
    }

    pub fn isPublic(self: Listing, event: []const u8) bool {
        const g = self.group(groupOf(event)) orelse return false;
        for (g.public) |e| if (std.mem.eql(u8, e, event)) return true;
        return false;
    }

    pub fn hasCap(self: Listing, cap: []const u8) bool {
        for (self.caps) |c| if (std.mem.eql(u8, c, cap)) return true;
        return false;
    }
};

pub const result: s.Type = s.object(&.{
    .{ .name = "tool", .summary = "Tool name", .type = s.string, .required = true },
    .{ .name = "version", .summary = "Server version", .type = s.string, .required = true },
    .{
        .name = "digest",
        .summary = "Complete-schema digest the server advertises in hello",
        .type = s.string,
    },
    .{
        .name = "caps",
        .summary = "Capabilities the server can negotiate in hello",
        .type = s.array(s.string),
        .required = true,
    },
    .{
        .name = "groups",
        .summary = "Verbs and events by name up to the first dot, sorted",
        .type = s.array(s.object(&.{
            .{ .name = "name", .summary = "Group name", .type = s.string, .required = true },
            .{
                .name = "verbs",
                .summary = "Wire verb names",
                .type = s.array(s.string),
                .required = true,
            },
            .{
                .name = "events",
                .summary = "Event types",
                .type = s.array(s.string),
                .required = true,
            },
            .{
                .name = "public",
                .summary = "Event types every subscriber gets without read",
                .type = s.array(s.string),
            },
        })),
        .required = true,
    },
});

pub const verb: s.Verb = .{
    .name = name,
    .summary = "List the server's verbs, events and capabilities by group, to feature-test by name",
    .grant = .none,
    .result = result,
};

/// Add `protocol.get` to a schema; the Dispatcher serves it itself.
pub fn merge(comptime model: s.Schema) s.Schema {
    for (model.verbs) |v| if (std.mem.eql(u8, v.name, name)) @compileError(
        "product cannot override protocol.get",
    );
    const all = model.verbs[0..model.verbs.len].* ++ [_]s.Verb{verb};
    var out = model;
    out.verbs = &all;
    return out;
}

/// The name up to the first `.`.
pub fn groupOf(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '.') orelse text.len];
}

/// Event types a schema's server accepts when the product sets no catalog:
/// the shared catalog's, if the schema has an `events` verb, else none.
pub fn defaultEvents(model: *const s.Schema) []const catalog.Entry {
    return if (model.find("events") != null) &catalog.entries else &.{};
}

/// Wire verb names a Dispatcher over `model` answers: the schema's verbs,
/// the grant verbs, `ping` and `protocol.get`. Duplicates are fine.
pub fn served(a: std.mem.Allocator, model: *const s.Schema) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (model.verbs) |v| try out.append(a, v.name);
    for (grant_verbs.verbs) |v| try out.append(a, v.name);
    try out.appendSlice(a, &.{ "ping", name });
    return out.items;
}

pub const Info = struct {
    tool: []const u8,
    version: []const u8,
    digest: ?[]const u8 = null,
    caps: []const []const u8 = &.{},
};

/// Build the listing. `verbs` and `events` may hold duplicates; all slices
/// are allocated in `a` (an arena) or borrowed from the inputs.
pub fn build(
    a: std.mem.Allocator,
    info: Info,
    verbs: []const []const u8,
    events: []const catalog.Entry,
) !Listing {
    const verb_names = try sortedUnique(a, verbs);
    const event_list = try a.alloc([]const u8, events.len);
    for (events, event_list) |e, *out| out.* = e.name;
    const event_names = try sortedUnique(a, event_list);
    var public_list: std.ArrayList([]const u8) = .empty;
    for (events) |e| if (e.public) try public_list.append(a, e.name);
    const public_names = try sortedUnique(a, public_list.items);
    var names: std.ArrayList([]const u8) = .empty;
    for (verb_names) |v| try names.append(a, groupOf(v));
    for (event_names) |e| try names.append(a, groupOf(e));
    const group_names = try sortedUnique(a, names.items);
    const groups = try a.alloc(Group, group_names.len);
    for (group_names, groups) |g, *out| out.* = .{
        .name = g,
        .verbs = try inGroup(a, verb_names, g),
        .events = try inGroup(a, event_names, g),
        .public = try inGroup(a, public_names, g),
    };
    return .{
        .tool = info.tool,
        .version = info.version,
        .digest = info.digest,
        .caps = info.caps,
        .groups = groups,
    };
}

fn inGroup(a: std.mem.Allocator, sorted: []const []const u8, g: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (sorted) |n| if (std.mem.eql(u8, groupOf(n), g)) try out.append(a, n);
    return out.items;
}

fn sortedUnique(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const copy = try a.dupe([]const u8, items);
    std.mem.sort([]const u8, copy, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var n: usize = 0;
    for (copy) |item| {
        if (n > 0 and std.mem.eql(u8, copy[n - 1], item)) continue;
        copy[n] = item;
        n += 1;
    }
    return copy[0..n];
}

/// A short human table: tool, version and digest, the capabilities, then
/// one line per group with its verbs and events named after the group. A
/// public event ends in `*`, and a closing line says what that means.
pub fn writeTable(w: *std.Io.Writer, listing: Listing) !void {
    try w.print("{s} {s}\n", .{ listing.tool, listing.version });
    if (listing.digest) |d| try w.print("schema  {s}\n", .{d});
    try w.writeAll("caps   ");
    if (listing.caps.len == 0) try w.writeAll(" -");
    for (listing.caps) |c| try w.print(" {s}", .{c});
    try w.writeAll("\n\n");
    var width: usize = "GROUP".len;
    for (listing.groups) |g| width = @max(width, g.name.len);
    try w.writeAll("GROUP");
    try w.splatByteAll(' ', width - "GROUP".len + 2);
    try w.writeAll("VERBS / EVENTS\n");
    for (listing.groups) |g| {
        try w.writeAll(g.name);
        try w.splatByteAll(' ', width - g.name.len + 2);
        try writeShort(w, g.name, g.verbs, &.{});
        if (g.events.len > 0) {
            try w.writeAll(if (g.verbs.len > 0) " / " else "/ ");
            try writeShort(w, g.name, g.events, g.public);
        }
        try w.writeAll("\n");
    }
    for (listing.groups) |g| if (g.public.len > 0) return w.writeAll(
        "\n* public: every subscriber gets it without read\n",
    );
}

/// Names after the group and its dot; a name equal to the group stays whole.
/// A name listed in `public` gets a trailing `*`.
fn writeShort(
    w: *std.Io.Writer,
    g: []const u8,
    names: []const []const u8,
    public: []const []const u8,
) !void {
    for (names, 0..) |n, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(if (n.len > g.len) n[g.len + 1 ..] else n);
        for (public) |p| if (std.mem.eql(u8, p, n)) try w.writeByte('*');
    }
}

test "build groups verbs and events by the name up to the first dot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const events = [_]catalog.Entry{
        .{ .name = "pane.exited", .resource_kind = "pane", .fields = &.{} },
        .{ .name = "command.started", .resource_kind = "pane", .fields = &.{} },
        .{ .name = "theme.changed", .resource_kind = "theme", .fields = &.{}, .public = true },
    };
    const listing = try build(
        a,
        .{ .tool = "demo", .version = "1.2.0", .digest = "sha256:00", .caps = &.{"cancel"} },
        &.{ "pane.open", "ping", "pane.close", "pane.open", "events" },
        &events,
    );
    try std.testing.expectEqual(@as(usize, 5), listing.groups.len);
    try std.testing.expectEqualStrings("command", listing.groups[0].name);
    try std.testing.expectEqual(@as(usize, 0), listing.groups[0].verbs.len);
    try std.testing.expectEqualStrings("pane", listing.groups[2].name);
    try std.testing.expectEqualStrings("pane.close", listing.groups[2].verbs[0]);
    try std.testing.expectEqualStrings("pane.open", listing.groups[2].verbs[1]);
    try std.testing.expectEqual(@as(usize, 2), listing.groups[2].verbs.len);
    try std.testing.expect(listing.hasVerb("pane.open") and !listing.hasVerb("pane.move"));
    try std.testing.expect(listing.hasEvent("pane.exited") and listing.hasCap("cancel"));
    try std.testing.expect(listing.isPublic("theme.changed") and !listing.isPublic("pane.exited"));
    try std.testing.expectEqual(@as(usize, 0), listing.groups[2].public.len);

    const json = try std.json.Stringify.valueAlloc(a, listing, .{});
    const back = try std.json.parseFromSliceLeaky(Listing, a, json, .{});
    try std.testing.expect(back.isPublic("theme.changed") and back.hasEvent("theme.changed"));

    var out: std.Io.Writer.Allocating = .init(a);
    try writeTable(&out.writer, listing);
    try std.testing.expectEqualStrings(
        \\demo 1.2.0
        \\schema  sha256:00
        \\caps    cancel
        \\
        \\GROUP    VERBS / EVENTS
        \\command  / started
        \\events   events
        \\pane     close open / exited
        \\ping     ping
        \\theme    / changed*
        \\
        \\* public: every subscriber gets it without read
        \\
    , out.written());
}
