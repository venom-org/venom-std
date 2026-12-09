const std = @import("std");
const proto = @import("proto");
const app = @import("root.zig");
const c = proto.os.c;
const t = std.testing;
const Value = std.json.Value;

/// An App over a socketpair. The test plays the server: it writes answers
/// before the call and reads the request after it.
const Fake = struct {
    app: app.App,
    peer: c_int,
    seen: std.ArrayList(u8) = .empty,

    fn init() !Fake {
        // The connection moves into the app; the far end stays with the test.
        const peer = try proto.testing.Peer.init(t.allocator, .{ .version = 0 });
        errdefer proto.os.close(peer.other);
        const client: proto.Client = .{
            .connection = peer.conn,
            .options = .{
                .tool = "venomx",
                .hello = .{ .identity = .{ .name = "test", .version = "0" } },
            },
        };
        return .{ .app = try app.App.init(t.allocator, client, "p3", 1000), .peer = peer.other };
    }

    fn deinit(self: *Fake) void {
        self.app.deinit();
        proto.os.close(self.peer);
        self.seen.deinit(t.allocator);
    }

    fn answer(self: *Fake, line: []const u8) !void {
        try t.expectEqual(@as(isize, @intCast(line.len)), c.write(self.peer, line.ptr, line.len));
    }

    /// The next request the app sent, as JSON.
    fn request(self: *Fake) !std.json.Parsed(Value) {
        while (std.mem.indexOfScalar(u8, self.seen.items, '\n') == null) {
            var buf: [4096]u8 = undefined;
            const n = c.read(self.peer, &buf, buf.len);
            if (n <= 0) return error.EndOfStream;
            try self.seen.appendSlice(t.allocator, buf[0..@intCast(n)]);
        }
        const end = std.mem.indexOfScalar(u8, self.seen.items, '\n').?;
        const parsed = try std.json.parseFromSlice(
            Value,
            t.allocator,
            self.seen.items[0..end],
            .{ .allocate = .alloc_always },
        );
        self.seen.replaceRangeAssumeCapacity(0, end + 1, &.{});
        return parsed;
    }

    fn expectRequest(self: *Fake, verb: []const u8, params: []const u8) !void {
        const r = try self.request();
        defer r.deinit();
        try t.expectEqualStrings(verb, r.value.object.get("verb").?.string);
        const got = try std.json.Stringify.valueAlloc(
            t.allocator,
            r.value.object.get("params").?,
            .{},
        );
        defer t.allocator.free(got);
        try t.expectEqualStrings(params, got);
    }
};

test "detect: outside a pane, or with no server, there is no app" {
    const none: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{"HOME=/home/u"} },
    };
    try t.expect(try app.App.detect(t.allocator, none, .{ .name = "notes" }) == null);
    const stale: std.process.Environ = .{
        .block = .{
            .slice = &[_:null]?[*:0]const u8{
                "VENOMX_PANE=p1",
                "VENOMX_SOCKET=/nonexistent-venom-test/x.sock",
            },
        },
    };
    try t.expect(try app.App.detect(t.allocator, stale, .{ .name = "notes" }) == null);
}

test "own-pane calls send the own pane and wait for their answer" {
    var f = try Fake.init();
    defer f.deinit();

    try f.answer("{\"id\":1,\"ok\":{\"pane\":\"p3\",\"tags\":[]}}\n");
    try f.app.setTags(&.{.{ .key = "app", .value = "notes" }}, &.{"old"});
    try f.expectRequest(
        "pane.tag",
        "{\"pane\":\"p3\",\"set\":[{\"key\":\"app\",\"value\":\"notes\"}],\"unset\":[\"old\"]}",
    );

    try f.answer("{\"id\":2,\"ok\":{\"pane\":\"p3\",\"level\":\"warn\"}}\n");
    try f.app.setAttention(.warn, "unsaved changes");
    try f.expectRequest(
        "pane.attention",
        "{\"pane\":\"p3\",\"level\":\"warn\",\"reason\":\"unsaved changes\"}",
    );

    try f.answer("{\"id\":3,\"ok\":{\"pane\":\"p3\",\"hints\":[]}}\n");
    try f.app.hints(
        &.{
            .{ .key = "ctrl+s", .label = "save" },
            .{ .key = "g g", .label = "go to top", .short = "top" },
        },
    );
    try f.expectRequest(
        "keys.hint",
        "{\"pane\":\"p3\",\"hints\":[{\"key\":\"ctrl+s\",\"label\":\"save\"},{\"key\":\"g g\"," ++
            "\"label\":\"go to top\",\"short\":\"top\"}]}",
    );

    try f.answer("{\"id\":4,\"ok\":{\"pane\":\"p3\",\"cols\":80,\"rows\":24}}\n");
    var info = try f.app.paneInfo();
    defer info.deinit();
    try f.expectRequest("pane.get", "{\"pane\":\"p3\"}");
    try t.expectEqual(@as(i64, 80), info.value.object.get("cols").?.integer);

    try f.answer("{\"id\":5,\"ok\":{\"pane\":\"p9\",\"session\":\"s0\"}}\n");
    var pop = try f.app.popup(.{ .argv = &.{ "notes", "--pick" }, .preset = "venomx.small" });
    defer pop.deinit();
    try f.expectRequest(
        "pane.popup",
        "{\"argv\":[\"notes\",\"--pick\"],\"preset\":\"venomx.small\"}",
    );
    try t.expectEqualStrings("p9", pop.string("pane").?);

    try f.answer("{\"id\":6,\"ok\":{\"id\":\"n1\"}}\n");
    var post = try f.app.notify(.{ .summary = "saved", .urgency = .low });
    defer post.deinit();
    try f.expectRequest("notify.post", "{\"summary\":\"saved\",\"urgency\":\"low\"}");
}

test "a refusal is error.Refused with its code; answers to other ids are skipped" {
    var f = try Fake.init();
    defer f.deinit();
    try f.answer(
        "{\"id\":99,\"ok\":{}}\n{\"id\":1,\"error\":{\"code\":\"denied.write\"," ++
            "\"message\":\"no\"}}\n",
    );
    try t.expectError(error.Refused, f.app.clearAttention());
    try t.expectEqualStrings("denied.write", f.app.lastError());
    try f.expectRequest("pane.attention", "{\"pane\":\"p3\",\"clear\":true}");
}

test "has: feature-test a verb from the protocol listing, asked once" {
    var f = try Fake.init();
    defer f.deinit();
    try f.answer(
        "{\"id\":1,\"ok\":{\"tool\":\"venomx\",\"version\":\"1\",\"caps\":[\"cancel\"]," ++
            "\"groups\":[{\"name\":\"pane\",\"verbs\":[\"pane.get\",\"pane.popup\"]," ++
            "\"events\":[]}],\"more\":1}}\n",
    );
    try t.expect(try f.app.has("pane.popup"));
    try t.expect(!try f.app.has("pane.fly"));
    try t.expect((try f.app.protocol()).hasCap("cancel"));
    try f.expectRequest("protocol.get", "{}");
}

test "watched events that arrive during a call wait for read; the stream's own items do not" {
    var f = try Fake.init();
    defer f.deinit();
    try f.app.watch(&.{"theme.changed"});
    try f.expectRequest("events", "{\"after\":\"\",\"types\":[\"theme.changed\"],\"follow\":true}");
    try t.expect(try f.app.read(0) == null);

    try f.answer("{\"id\":1,\"item\":{\"seq\":4,\"type\":\"state.snapshot\",\"data\":{}}}\n" ++
        "{\"id\":1,\"item\":{\"seq\":5,\"type\":\"theme.changed\",\"data\":{\"name\":\"dusk\"," ++
        "\"kind\":\"dark\"}}}\n" ++
        "{\"id\":2,\"ok\":{\"name\":\"dusk\"}}\n" ++
        "{\"id\":1,\"item\":{\"seq\":6,\"type\":\"theme.changed\",\"data\":{\"name\":\"dawn\"," ++
        "\"kind\":\"light\"}}}\n");
    var theme = try f.app.theme();
    defer theme.deinit();
    try f.expectRequest("theme.get", "{\"from_pane\":\"p3\"}");
    try t.expect(f.app.pending());

    const first = (try f.app.read(0)).?;
    defer first.deinit();
    try t.expectEqualStrings("theme.changed", first.type);
    try t.expectEqualStrings("dusk", first.data.object.get("name").?.string);
    const second = (try f.app.read(0)).?;
    defer second.deinit();
    try t.expectEqualStrings("dawn", second.data.object.get("name").?.string);
    try t.expect(try f.app.read(0) == null);

    try f.answer("{\"id\":1,\"error\":{\"code\":\"unavailable.event_gap\",\"message\":\"gap\"}}\n");
    try t.expectError(error.EventsEnded, f.app.read(100));
}

test "theme: while no screen shows the pane, the server's default" {
    var f = try Fake.init();
    defer f.deinit();
    try f.answer(
        "{\"id\":1,\"error\":{\"code\":\"not_found.viewer\",\"message\":\"m\"}}\n{\"id\":2," ++
            "\"ok\":{\"name\":\"trve\"}}\n",
    );
    var theme = try f.app.theme();
    defer theme.deinit();
    try t.expectEqualStrings("trve", theme.string("name").?);
    try f.expectRequest("theme.get", "{\"from_pane\":\"p3\"}");
    try f.expectRequest("theme.get", "{}");
}
