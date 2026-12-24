//! The CLI generator: `WithBootstrap` checks a product's verb schema and
//! local commands at compile time and returns the type that parses argv,
//! writes help and runs the CLI. The run-time side is in `runtime.zig`.

const std = @import("std");
const proto = @import("proto");
const xdg = @import("xdg");
const s = proto.schema;
const Value = std.json.Value;
const cli = @import("root.zig");
const cli_digest = @import("digest.zig");
const manifest = @import("manifest.zig");
const runtime = @import("runtime.zig");
const mcp = @import("mcp.zig");
const shared = @import("shared.zig");
const docs = @import("docs.zig");
const screens = @import("screens.zig");
const Invocation = cli.Invocation;
const spelling = cli.spelling;

fn flagName(comptime name: []const u8) []const u8 {
    var out: [name.len]u8 = undefined;
    for (name, 0..) |ch, i| out[i] = if (ch == '_') '-' else ch;
    return std.fmt.comptimePrint("{s}", .{out});
}

const ping: s.Verb = .{
    .name = "ping",
    .summary = "Check daemon connectivity",
    .result = .{ .kind = .object, .fields = &.{} },
    .grant = .none,
};

/// Product manifests cannot override local bootstrap, protocol or shared
/// names. The standard bundle (`skill`, `skill.install`, `doctor`), the
/// grant verbs and `protocol.get` merge into `schema`; bind the first with
/// `Standard(G)` (the Dispatcher serves the others). Local verbs (`serve`,
/// `mcp`, `completions`, `docs`, `protocol`) run in-process and are never
/// sent to the daemon or listed as MCP tools.
///
/// `input` is a normalized model, optionally merged with shared bundles
/// (`cfg.merge`); `manifest_examples` feed docs and the skill. `extension`
/// is the compiled bootstrap extension, separate from the closed format-1
/// manifest, `.{}` for none. `serve_params` uses manifest parameter records
/// (including native defaults).
/// `whoami` holds the product's members of the `whoami` result, as manifest
/// field records; `proto.DispatcherOptions.whoami` fills them.
/// `startup` is an optional shared.StartupPolicy keyed to a product verb.
/// `local` holds product-local commands, served by Local.init at run time.
pub fn WithBootstrap(
    comptime input: s.Schema,
    comptime manifest_examples: []const manifest.Example,
    comptime extension: anytype,
) type {
    @setEvalBranchQuota(2_000_000);
    for (@typeInfo(@TypeOf(extension)).@"struct".field_names) |name| {
        if (!std.mem.eql(u8, name, "serve_params") and
            !std.mem.eql(u8, name, "startup") and
            !std.mem.eql(u8, name, "whoami") and
            !std.mem.eql(u8, name, "local"))
            @compileError("cli: unknown bootstrap extension member '" ++ name ++ "'");
    }
    const policy: ?shared.StartupPolicy = if (@hasField(@TypeOf(extension), "startup"))
        .{ .verb = extension.startup.verb, .summary = extension.startup.summary }
    else
        null;
    const members = if (@hasField(@TypeOf(extension), "whoami")) manifest.normalize(
        .{ .format = 1, .tool = input.tool, .summary = input.summary, .verbs = .{.{
            .name = "whoami",
            .summary = "The product's members",
            .grant = .none,
            .result = .{ .kind = .object, .fields = extension.whoami },
        }} },
    ).verbs[0].result.fields.? else &.{};
    const model = proto.listing.merge(proto.grant_verbs.mergeWith(
        shared.merge(shared.withPolicy(input, policy)),
        members,
    ));
    const records = if (@hasField(@TypeOf(extension), "local")) extension.local else .{};
    const product = manifest.normalizeLocal(
        .{ .format = 1, .tool = input.tool, .summary = input.summary, .verbs = records },
    );
    for (product.verbs) |v| {
        if (shared.reserved(v.name) or
            std.mem.eql(u8, v.name, "ping") or
            std.mem.startsWith(u8, v.name, "ping."))
            @compileError("cli: reserved local command name");
        for (model.verbs ++ shared.local) |remote| {
            if (pathCollision(v.name, remote.name))
                @compileError("cli: local command collides with verb '" ++ remote.name ++ "'");
        }
        for (product.verbs) |other| {
            if (!std.mem.eql(u8, v.name, other.name) and pathCollision(v.name, other.name))
                @compileError("cli: local command path collision");
        }
    }
    const locals = manifest.normalize(
        .{ .format = 1, .tool = input.tool, .summary = input.summary, .verbs = .{.{
            .name = "serve",
            .summary = "Start the daemon",
            .grant = .none,
            .params = if (@hasField(@TypeOf(extension), "serve_params"))
                extension.serve_params
            else
                .{},
            .result = .{ .kind = .object, .fields = .{} },
        }} },
    );
    const local = blk: {
        var out = shared.local;
        for (&out) |*v| if (std.mem.eql(u8, v.name, "serve")) {
            v.params = locals.verbs[0].params;
            if (policy != null) v.errors = &shared.startup_errors;
        };
        break :blk out ++ product.verbs[0..product.verbs.len].*;
    };
    // Shared names are reserved, so product pages cannot collide with them.
    docs.checkPageNames(&(model.verbs[0..model.verbs.len].* ++ local ++ [_]s.Verb{ping}));
    for (model.verbs ++ local) |v| {
        _ = mcp.toolName(v.name); // fails generation for names over 128 bytes
        for (v.params) |p| for ([_][]const u8{
            "json",
            "socket",
            "server",
            "help",
            "timeout",
        }) |global| {
            if (std.mem.eql(u8, p.name, global))
                @compileError("cli: parameter collides with global flag '" ++ global ++ "'");
        };
    }
    return struct {
        pub const schema = model;
        pub const startup_policy = policy;
        /// Manifest examples, for docs and skill generation.
        pub const examples = manifest_examples ++ manifest.examples(.{ .verbs = records });
        pub const local_commands = product.verbs;

        pub fn isProductLocal(name: []const u8) bool {
            for (local_commands) |v| if (std.mem.eql(u8, v.name, name)) return true;
            return false;
        }

        pub fn isLocal(name: []const u8) bool {
            return shared.isLocal(name) or isProductLocal(name);
        }

        pub fn isInteractive(name: []const u8) bool {
            inline for (records) |record| {
                if (std.mem.eql(u8, record.name, name))
                    return if (@hasField(@TypeOf(record), "interactive"))
                        record.interactive
                    else
                        false;
            }
            return false;
        }

        pub const verbs = blk: {
            @setEvalBranchQuota(2_000_000);
            const extra = local ++ [_]s.Verb{ping};
            var all: [model.verbs.len + extra.len]s.Verb = undefined;
            @memcpy(all[0..model.verbs.len], model.verbs);
            @memcpy(all[model.verbs.len..], &extra);
            std.mem.sort(s.Verb, &all, {}, struct {
                fn less(_: void, a: s.Verb, b: s.Verb) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            break :blk all;
        };

        const needs_value = "option needs a value; use '=' for values starting with '-'";

        /// All allocations belong to `arena`; argv omits argv[0]. Errors are
        /// values so --json survives usage failures. Only OOM is a Zig error.
        pub fn parse(arena: std.mem.Allocator, argv: []const []const u8) !Invocation {
            @setEvalBranchQuota(200_000);
            var call: Invocation = .{};
            // Dash-leading values must use '=', so this cannot mistake a
            // valid parameter value for the global switch.
            for (argv) |arg| {
                if (std.mem.eql(u8, arg, "--")) break;
                if (std.mem.eql(u8, arg, "--json")) call.json = true;
            }
            // `bare` marks a flag with no value: next word absent or another option.
            const Raw = struct {
                name: []const u8,
                value: []const u8,
                equals: bool,
                bare: bool = false,
            };
            var flags: std.ArrayList(Raw) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var path: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < argv.len) : (i += 1) {
                const arg = argv[i];
                if (std.mem.eql(u8, arg, "--")) {
                    if (i + 1 != argv.len)
                        return bad(
                            call,
                            "invalid_params.usage",
                            "positional arguments are not supported",
                            null,
                        );
                    break;
                }
                if (std.mem.startsWith(u8, arg, "--")) {
                    const split = std.mem.indexOfScalar(u8, arg, '=');
                    const name = arg[2 .. split orelse arg.len];
                    if (seen.contains(name))
                        return bad(call, "invalid_params.usage", "repeated option", name);
                    try seen.put(arena, name, {});
                    if (std.mem.eql(u8, name, "json") or std.mem.eql(u8, name, "help")) {
                        if (split != null)
                            return bad(
                                call,
                                "invalid_params.usage",
                                "switch does not take a value",
                                name,
                            );
                        if (std.mem.eql(u8, name, "help")) call.help = true;
                        continue;
                    }
                    const bare = split == null and
                        (i + 1 == argv.len or std.mem.startsWith(u8, argv[i + 1], "-"));
                    const text = if (split) |eq| arg[eq + 1 ..] else if (bare) "true" else blk: {
                        i += 1;
                        break :blk argv[i];
                    };
                    if (std.mem.eql(u8, name, "socket")) {
                        if (bare) return bad(call, "invalid_params.usage", needs_value, name);
                        call.socket = text;
                        continue;
                    }
                    if (std.mem.eql(u8, name, "server")) {
                        if (bare) return bad(call, "invalid_params.usage", needs_value, name);
                        if (!xdg.validServer(text)) return bad(
                            call,
                            "invalid_params.server",
                            "a server name is 1 to 64 letters, digits, '-' or '_'",
                            name,
                        );
                        call.server = text;
                        continue;
                    }
                    try flags.append(
                        arena,
                        .{ .name = name, .value = text, .equals = split != null, .bare = bare },
                    );
                    continue;
                }
                if (arg.len == 0 or arg[0] == '-')
                    return bad(call, "invalid_params.usage", "unknown command or option", null);
                if (path.items.len > 0) try path.append(arena, ' ');
                try path.appendSlice(arena, arg);
                // Every token must select a child, not bypass an unknown group.
                var found = false;
                inline for (verbs) |v| {
                    const canonical = comptime spelling(v.name);
                    if (std.mem.eql(u8, path.items, canonical) or
                        (std.mem.startsWith(
                            u8,
                            canonical,
                            path.items,
                        ) and canonical[path.items.len] == ' ')) found = true;
                    if (std.mem.eql(u8, path.items, v.name)) {
                        path.items.len = 0;
                        try path.appendSlice(arena, canonical);
                        found = true;
                    }
                }
                if (!found) return bad(call, "invalid_params.usage", "unknown command", arg);
            }
            if (call.socket != null and call.server != null) return bad(
                call,
                "invalid_params.usage",
                "give at most one of --server and --socket",
                "server",
            );
            call.name = path.items;
            inline for (&verbs) |*v| if (std.mem.eql(u8, call.name, comptime spelling(v.name))) {
                call.verb = v;
                call.name = v.name;
            };
            if (call.verb == null) {
                if (flags.items.len != 0 or (!call.help and path.items.len != 0))
                    return bad(call, "invalid_params.usage", "select a command", null);
                call.help = true;
                return call;
            }
            for (flags.items) |f| {
                var field: ?s.Field = null;
                inline for (verbs) |v| {
                    if (std.mem.eql(u8, call.name, v.name)) inline for (v.params) |p| {
                        if (std.mem.eql(u8, f.name, comptime flagName(p.name))) field = p;
                    };
                }
                const p = field orelse return bad(
                    call,
                    "invalid_params.unknown",
                    "unknown option",
                    f.name,
                );
                if (f.bare and p.type.kind != .boolean)
                    return bad(call, "invalid_params.usage", needs_value, f.name);
                if (p.type.kind == .boolean and !f.equals and !f.bare)
                    return bad(
                        call,
                        "invalid_params.type",
                        "booleans take --name, --name=true or --name=false",
                        p.name,
                    );
                const value = switch (try flagValue(arena, p.type, f.value)) {
                    .value => |v| v,
                    .rejected => |r| return bad(call, r.code, r.message, p.name),
                };
                try call.params.object.put(arena, p.name, value);
            }
            if (!call.help)
                if (try s.validateParams(arena, call.verb.?.params, &call.params)) |f| return bad(
                    call,
                    f.code(),
                    "parameter validation failed",
                    f.path,
                );
            return call;
        }

        pub fn help(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
            @setEvalBranchQuota(200_000);
            var out: std.Io.Writer.Allocating = .init(arena);
            const w = &out.writer;
            try w.print(
                "{s} — {s}\nUsage: {s} <command> [options]\n\n",
                .{ schema.tool, schema.summary, schema.tool },
            );
            inline for (verbs) |v| {
                const canonical = comptime spelling(v.name);
                if (name.len == 0 or
                    std.mem.eql(u8, name, v.name) or
                    std.mem.eql(u8, name, canonical) or
                    (std.mem.startsWith(u8, canonical, name) and canonical[name.len] == ' '))
                {
                    try w.print(
                        "{s}  {s}\n  wire: {s}; grant: {s}",
                        .{ canonical, v.summary, v.name, @tagName(v.grant) },
                    );
                    if (v.resource) |r| try w.print(" on {s}", .{r});
                    try w.writeAll("\n");
                    inline for (v.params) |p| {
                        try w.print(
                            "  --{s} <{s}>  {s}{s}",
                            .{
                                comptime flagName(p.name),
                                @tagName(p.type.kind),
                                p.summary,
                                if (p.required) " (required)" else "",
                            },
                        );
                        if (p.default) |d| try w.print("; default: {s}", .{d});
                        if (p.type.comma_list) try w.writeAll("; JSON, or comma-separated: a,b");
                        if (p.type.choices) |choices| {
                            try w.writeAll("; choices:");
                            for (choices) |c| try w.print(" {s}", .{c});
                        }
                        try w.writeAll("\n");
                    }
                    if (v.streams)
                        try w.writeAll(
                            "  Streams NDJSON items; final success summary is suppressed.\n",
                        );
                    switch (v.exit) {
                        .standard => {},
                        .result => |field| try w.print(
                            "  Success exit status: result.{s}\n",
                            .{field},
                        ),
                    }
                    try w.writeAll("\n");
                }
            }
            try w.writeAll(
                "Global options: --json  --server <name>  --socket <path>  --help\nDotted wire " ++
                    "aliases are accepted. Values starting with '-' require '='.\nA bare boolean flag means " ++
                    "true, or give '=true' or '=false'; arrays/objects take JSON. Flags cannot " ++
                    "repeat.\n",
            );
            return out.toOwnedSlice();
        }

        /// The `--help` map, built at compile time from the product's own
        /// verbs (shared bundle, grant and bootstrap verbs left out) and the
        /// manifest's `start_here`.
        pub const help_map = helpMap(input, product.verbs, &verbs);

        /// `--help` for people. With no command or group: the map (see
        /// `screens.writeHelp`). Otherwise the flags, grants and limits of
        /// the matching commands, as `help` gives them.
        pub fn writeHelp(
            arena: std.mem.Allocator,
            w: *std.Io.Writer,
            look: screens.Look,
            version: []const u8,
            name: []const u8,
        ) !void {
            if (name.len == 0) {
                var view = help_map;
                view.version = version;
                return screens.writeHelp(w, look, view);
            }
            try w.writeAll(try help(arena, name));
        }

        /// The `protocol` listing of this build: its wire verbs (no local
        /// commands), `events` (null: the shared catalog when the schema
        /// has an `events` verb) and the server's hello `caps`.
        pub fn listing(
            arena: std.mem.Allocator,
            version: []const u8,
            caps: []const []const u8,
            events: ?[]const proto.events.catalog.Entry,
        ) !proto.listing.Listing {
            var names: std.ArrayList([]const u8) = .empty;
            for (verbs) |v| if (!isLocal(v.name)) try names.append(arena, v.name);
            const d = try cli_digest.compute(@This(), arena);
            return proto.listing.build(
                arena,
                .{
                    .tool = schema.tool,
                    .version = version,
                    .digest = try arena.dupe(u8, &d),
                    .caps = caps,
                },
                names.items,
                events orelse proto.listing.defaultEvents(&schema),
            );
        }

        /// Complete-schema digest, for `hello.schema`
        /// (`proto.Server` hello options) and `Standard` options.
        pub fn digest(gpa: std.mem.Allocator) !cli_digest.Digest {
            return cli_digest.compute(@This(), gpa);
        }

        /// RunOptions fields plus a typed `.local = Local.init(&impl)` when
        /// local commands are declared. Missing/extra handler names fail builds.
        pub fn run(gpa: std.mem.Allocator, argv: []const []const u8, options: anytype) !u8 {
            return runtime.run(@This(), gpa, argv, options);
        }
    };
}

/// The command path of a START HERE entry: its words up to the first
/// argument hint (`<name>`, `--flag`, `[...]`, a quoted value).
fn commandPath(comptime command: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, command, ' ');
    var end: usize = 0;
    while (it.next()) |word| {
        if (word[0] == '<' or word[0] == '-' or word[0] == '[' or word[0] == '"') break;
        end = it.index;
    }
    return command[0..end];
}

fn helpMap(
    comptime input: s.Schema,
    comptime locals: []const s.Verb,
    comptime all: []const s.Verb,
) screens.HelpView {
    @setEvalBranchQuota(2_000_000);
    var view: screens.HelpView = .{
        .name = input.tool,
        .version = "",
        .description = input.summary,
    };
    var start: []const screens.Line = &.{};
    for (input.start_here) |e| {
        const path = commandPath(e.command);
        var summary = e.summary;
        if (path.len == 0) {
            if (e.command.len != 0)
                @compileError(
                    "cli: start_here command must start with a command: '" ++ e.command ++ "'",
                );
            if (summary.len == 0)
                @compileError("cli: start_here for the bare command needs a summary");
            if (view.bare != null) @compileError("cli: duplicate bare start_here entry");
            view.bare = summary;
            continue;
        }
        var known = false;
        for (all) |v| {
            const canonical = spelling(v.name);
            if (std.mem.eql(u8, canonical, path)) {
                known = true;
                if (summary.len == 0) summary = v.summary;
            } else if (std.mem.startsWith(u8, canonical, path) and canonical[path.len] == ' ')
                known = true;
        }
        if (!known) @compileError("cli: start_here names an unknown command: '" ++ path ++ "'");
        if (summary.len == 0)
            @compileError("cli: start_here for a group needs a summary: '" ++ path ++ "'");
        if (view.example == null) view.example = e.command;
        start = start ++ &[_]screens.Line{.{ .command = e.command, .summary = summary }};
    }
    view.start_here = start;

    // Hidden groups and commands must name something the product declares.
    for (input.help_hidden) |h| {
        var known = false;
        for (all) |v| {
            const canonical = spelling(v.name);
            if (std.mem.eql(u8, canonical, h) or
                (std.mem.startsWith(u8, canonical, h) and canonical[h.len] == ' ')) known = true;
        }
        if (!known)
            @compileError("cli: help_hidden names an unknown group or command: '" ++ h ++ "'");
    }

    // Groups: the first word of each product command, with its second words
    // in name order. A lone command shows the first sentence of its summary.
    // `help_hidden` groups and commands are left out.
    var sorted = input.verbs[0..input.verbs.len].* ++ locals[0..locals.len].*;
    std.mem.sort(s.Verb, &sorted, {}, struct {
        fn less(_: void, a: s.Verb, b: s.Verb) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var groups: []const screens.Line = &.{};
    var i: usize = 0;
    while (i < sorted.len) {
        const group = sorted[i].name[0 .. std.mem.indexOfScalar(
            u8,
            sorted[i].name,
            '.',
        ) orelse sorted[i].name.len];
        var lone: ?[]const u8 = null;
        var commands: []const u8 = "";
        var last: []const u8 = "";
        while (i < sorted.len) : (i += 1) {
            const name = sorted[i].name;
            if (!std.mem.eql(u8, name, group) and
                !(std.mem.startsWith(u8, name, group) and name[group.len] == '.')) break;
            if (hidden(input.help_hidden, spelling(group))) continue;
            if (name.len == group.len) {
                lone = firstSentence(sorted[i].summary);
                continue;
            }
            const rest = name[group.len + 1 ..];
            const word = spelling(rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len]);
            if (hidden(input.help_hidden, spelling(group) ++ " " ++ word)) continue;
            if (std.mem.eql(u8, word, last)) continue;
            commands = if (commands.len == 0) word else commands ++ " " ++ word;
            last = word;
        }
        const summary = if (commands.len > 0) commands else lone orelse continue;
        groups = groups ++ &[_]screens.Line{.{ .command = spelling(group), .summary = summary }};
    }
    view.groups = groups;
    return view;
}

fn hidden(comptime list: []const []const u8, comptime path: []const u8) bool {
    for (list) |h| if (std.mem.eql(u8, h, path)) return true;
    return false;
}

/// A summary up to its first sentence end (`. ` or a final `.`), without
/// the full stop.
fn firstSentence(comptime summary: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, summary, ". ") orelse summary.len;
    return std.mem.trimEnd(u8, summary[0..end], ".");
}

fn bad(call: Invocation, code: []const u8, message: []const u8, param: ?[]const u8) Invocation {
    var result = call;
    result.failure = .{ .code = code, .message = message, .param = param };
    return result;
}

/// A flag's text as the parameter's JSON value, or why it is not one.
const FlagValue = union(enum) {
    value: Value,
    rejected: struct { code: []const u8, message: []const u8 },

    fn reject(code: []const u8, message: []const u8) FlagValue {
        return .{ .rejected = .{ .code = code, .message = message } };
    }
};

/// Strings and integers are taken as they are; a `comma_list` value may be
/// `a,b`; anything else is JSON.
fn flagValue(arena: std.mem.Allocator, t: s.Type, text: []const u8) !FlagValue {
    if (t.kind == .string) {
        if (!std.unicode.utf8ValidateSlice(text))
            return .reject("invalid_params.type", "expected UTF-8 text");
        return .{ .value = .{ .string = text } };
    }

    if (t.kind == .integer) {
        if (!decimal(text))
            return .reject("invalid_params.type", "expected a signed decimal integer");
        const integer = std.fmt.parseInt(i64, text, 10) catch
            return .reject("invalid_params.range", "integer out of range");
        return .{ .value = .{ .integer = integer } };
    }

    if (commaSeparated(t, text)) {
        if (!std.unicode.utf8ValidateSlice(text))
            return .reject("invalid_params.type", "expected UTF-8 text");
        var items: std.json.Array = .init(arena);
        var parts = std.mem.splitScalar(u8, text, ',');
        while (parts.next()) |part| {
            if (part.len == 0)
                return .reject(
                    "invalid_params.type",
                    "empty item in a comma-separated list; use a JSON array for empty strings",
                );
            try items.append(.{ .string = part });
        }
        return .{ .value = .{ .array = items } };
    }

    const value = std.json.parseFromSliceLeaky(
        Value,
        arena,
        text,
        .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .reject("invalid_params.type", "invalid option value"),
    };
    return .{ .value = value };
}

/// Whether a flag value for `t` is a comma-separated list rather than JSON: `t`
/// opted in with `comma_list` and the value can't be meant as JSON. A leading
/// `[` stays JSON, so a malformed array fails instead of becoming odd items.
fn commaSeparated(t: s.Type, value: []const u8) bool {
    if (!t.comma_list) return false;
    return !std.mem.startsWith(u8, std.mem.trimStart(u8, value, " \t\r\n"), "[");
}

fn decimal(text: []const u8) bool {
    const digits = if (std.mem.startsWith(u8, text, "-") or
        std.mem.startsWith(u8, text, "+")) text[1..] else text;
    if (digits.len == 0) return false;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn pathCollision(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or
        (a.len > b.len and std.mem.startsWith(u8, a, b) and a[b.len] == '.') or
        (b.len > a.len and std.mem.startsWith(u8, b, a) and b[a.len] == '.');
}
