//! What a product says about its callers, over a real socket: its guard on
//! every way in, and its members of `whoami`.

const std = @import("std");
const proto = @import("proto");
const cli = @import("root.zig");
const testing = @import("testing.zig");
const t = std.testing;
const a = t.allocator;
const Value = std.json.Value;

const manifest = .{
    .format = 1,
    .tool = "guard-test",
    .summary = "Guard fixture",
    .verbs = .{.{
        .name = "agent.start",
        .summary = "Start an agent",
        .result = .{ .kind = .null },
        .grant = .spawn,
    }},
};

const G = cli.WithBootstrap(cli.manifest.normalize(manifest), &.{}, .{ .whoami = .{.{
    .name = "agent",
    .summary = "The agent that is calling",
    .type = .{ .kind = .object, .fields = .{
        .{
            .name = "id",
            .summary = "Its id",
            .type = .{ .kind = .string },
            .required = true,
        },
        .{ .name = "lead", .summary = "Who started it", .type = .{ .kind = .string } },
    } },
}} });

/// A daemon whose callers hold every right, and may use it for little.
const Daemon = struct {
    dir: proto.testing.PrivateDir,
    path: [:0]u8,
    starts: usize = 0,
    standard: cli.Standard(G) = .{},
    registry: proto.grants.Registry,
    dispatcher: proto.Dispatcher = undefined,
    server: proto.Server = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    pub fn call(self: *Daemon, c: *proto.Call) anyerror!void {
        self.starts += 1;
        return c.ok(null);
    }

    pub fn refuse(
        _: *Daemon,
        _: proto.grants.Identity,
        verb: *const proto.schema.Verb,
    ) ?proto.Refusal {
        for ([_][]const u8{ "agent.start", "whoami", "protocol.get" }) |may|
            if (std.mem.eql(u8, verb.name, may)) return null;
        return .{ .code = "denied.agent_caller", .message = "not for agents" };
    }

    pub fn whoami(
        _: *Daemon,
        _: proto.grants.Identity,
        to: *proto.grant_verbs.Whoami.Members,
    ) anyerror!void {
        try to.put("agent", .{ .id = "a7", .lead = @as(?[]const u8, null) });
    }

    fn start() !*Daemon {
        const d = try a.create(Daemon);
        errdefer a.destroy(d);
        d.* = .{
            .dir = try .init(a),
            .path = undefined,
            .registry = undefined,
        };
        errdefer d.dir.deinit();
        d.path = try d.dir.file("d.sock");
        errdefer a.free(d.path);
        d.registry = try .init(a, "guard-test", .{ .isolation = false });
        errdefer d.registry.deinit();

        const bindings = [_]proto.Binding{
            .{ .verb = "agent.start", .handler = .init(d) },
        } ++ d.standard.bindings();
        d.dispatcher = try .init(a, &G.schema, &bindings, .{
            .guard = .init(d),
            .whoami = .init(d),
        }, null);
        errdefer d.dispatcher.deinit();
        d.server = try .init(a, .{
            .hello = .{ .identity = .{ .name = "guard-test", .version = "0" } },
            .path = .{ .socket = d.path },
            .registry = &d.registry,
        }, d.dispatcher.handler());
        errdefer d.server.deinit();
        d.thread = try .spawn(.{}, loop, .{d});
        return d;
    }

    fn loop(d: *Daemon) void {
        while (!d.stop.load(.monotonic)) d.server.poll(10) catch {};
    }

    fn deinit(d: *Daemon) void {
        d.stop.store(true, .monotonic);
        d.thread.join();
        d.server.deinit();
        d.dispatcher.deinit();
        d.registry.deinit();
        a.free(d.path);
        d.dir.deinit();
        a.destroy(d);
    }
};

/// One request, as each way in takes it, and the code it is refused with.
const Case = struct {
    verb: []const u8,
    params: []const u8,
    tool: []const u8,
    argv: []const []const u8,
    code: ?[]const u8 = "denied.agent_caller",
};

const cases = [_]Case{
    .{
        .verb = "agent.start",
        .params = "{}",
        .tool = "agent_dstart",
        .argv = &.{ "agent", "start" },
        .code = null,
    },
    .{
        .verb = "whoami",
        .params = "{}",
        .tool = "whoami",
        .argv = &.{"whoami"},
        .code = null,
    },
    .{
        .verb = "grant.issue",
        .params = "{\"grants\":[]}",
        .tool = "grant_dissue",
        .argv = &.{ "grant", "issue", "--grants=[]" },
    },
    .{
        .verb = "grant.revoke",
        .params = "{\"principal\":\"g2\"}",
        .tool = "grant_drevoke",
        .argv = &.{ "grant", "revoke", "--principal", "g2" },
    },
    .{
        .verb = "grant.list",
        .params = "{}",
        .tool = "grant_dlist",
        .argv = &.{ "grant", "list" },
    },
    .{ .verb = "audit", .params = "{}", .tool = "audit", .argv = &.{"audit"} },
    .{
        .verb = "skill.install",
        .params = "{\"target\":\"codex\"}",
        .tool = "skill_dinstall",
        .argv = &.{ "skill", "install", "--target", "codex" },
    },
};

fn expectAnswer(case: Case, result: ?Value, code: ?[]const u8) !void {
    if (case.code) |want| return t.expectEqualStrings(want, code orelse "none");
    try t.expectEqual(@as(?[]const u8, null), code);
    if (!std.mem.eql(u8, case.verb, "whoami")) return;
    try t.expectEqualStrings("unknown", proto.json.str(result, "principal").?);
    const agent = proto.json.get(result, "agent").?;
    try t.expectEqualStrings("a7", proto.json.str(agent, "id").?);
    try t.expectEqual(@as(usize, 1), agent.object.count());
}

test "a guard refuses on the socket, over MCP and on the command line" {
    const d = try Daemon.start();
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const hello: proto.HelloOptions = .{ .identity = .{ .name = "guard-test", .version = "0" } };
    var client = try proto.Client.connect(a, .{
        .tool = "guard-test",
        .path = .{ .socket = d.path },
        .hello = hello,
    }, .{ .timeout_ms = 5000 });
    defer client.deinit();

    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.verb});

        const params = try std.json.parseFromSliceLeaky(Value, aa, case.params, .{});
        var response = try client.call(1, case.verb, params, .{ .timeout_ms = 5000 });
        defer response.deinit();
        try switch (response.body) {
            .ok => |result| expectAnswer(case, result, null),
            .@"error" => |e| expectAnswer(case, null, e.code),
            .item => error.TestUnexpectedResult,
        };

        const line = try std.fmt.allocPrint(
            aa,
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
                "\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}\n",
            .{ case.tool, case.params },
        );
        const said = try std.json.parseFromSliceLeaky(
            Value,
            aa,
            try testing.mcpSession(G, aa, line, .{ .path = .{ .socket = d.path } }),
            .{},
        );
        const answer = proto.json.get(said, "result").?;
        const text = proto.json.str(answer.object.get("content").?.array.items[0], "text").?;
        const content = try std.json.parseFromSliceLeaky(Value, aa, text, .{});
        try expectAnswer(
            case,
            proto.json.get(content, "result"),
            proto.json.str(proto.json.get(content, "error"), "code"),
        );

        var out = testing.Output.init();
        defer out.deinit();
        const argv = try std.mem.concat(aa, []const u8, &.{
            case.argv,
            &.{ "--json", "--socket", d.path },
        });
        const status = try cli.runtime.run(G, a, argv, out.options());
        try t.expectEqual(@as(u8, if (case.code == null) 0 else 4), status);
        const printed = try std.json.parseFromSliceLeaky(Value, aa, out.out.written(), .{});
        try expectAnswer(case, printed, proto.json.str(proto.json.get(printed, "error"), "code"));
    }
    try t.expectEqual(@as(usize, 3), d.starts);
    // The owner and the unknown caller: nobody got a grant.
    try t.expectEqual(@as(usize, 2), d.registry.entries.items.len);
}

test "the members of whoami are in the schema and in no other verb" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const fields = G.schema.find("whoami").?.result.fields.?;
    try t.expectEqualStrings("agent", fields[fields.len - 1].name);
    const listed = G.schema.find("grant.list").?.result.fields.?[0].type.items.?.fields.?;
    try t.expectEqual(fields.len - 1, listed.len);

    const tools = (try cli.mcp.catalog(G, aa)).object.get("tools").?.array.items;
    for (tools) |tool| if (std.mem.eql(u8, proto.json.str(tool, "name").?, "whoami")) {
        const schema = try std.json.Stringify.valueAlloc(aa, tool, .{});
        try t.expect(std.mem.indexOf(u8, schema, "The agent that is calling") != null);
    };

    // Without members nothing changes for a product.
    const plain = testing.Generator(manifest);
    try t.expectEqual(listed.len, plain.schema.find("whoami").?.result.fields.?.len);
}
