const std = @import("std");
const cfg = @import("root.zig");
const json = cfg.json;

const Mode = enum { auto, dark, light };
const Layer = enum { tile, float, drawer };
const Axis = enum { rows, cols };

const Tree = struct {
    axis: ?Axis = null,
    ratio: ?u16 = null,
    argv: []const []const u8 = &.{},
    children: []const Tree = &.{},
};

const Preset = struct { width: []const u8 = "50%", height: []const u8 = "50%" };

const Rule = struct {
    when: struct { app: ?[]const u8 = null, title: ?[]const u8 = null } = .{},
    layer: ?Layer = null,
    float: ?[]const u8 = null,
};

const Exec = struct { argv: []const []const u8, cwd: ?[]const u8 = null, env: cfg.StringMap = .{} };
const Workspace = struct { name: []const u8, tree: ?Tree = null };
const Session = struct { name: []const u8, workspaces: []const Workspace = &.{} };

const Config = struct {
    theme: struct {
        dark: []const u8 = "trve",
        light: []const u8 = "bone",
        mode: Mode = .auto,
    } = .{},
    keys: struct { mod: []const u8 = "super", root: cfg.StringMap = .{} } = .{},
    floats: struct { presets: cfg.Map(Preset) = .{} } = .{},
    rules: []const Rule = &.{},
    autostart: struct { exec: []const Exec = &.{}, sessions: []const Session = &.{} } = .{},
};

const example =
    \\{
    \\  "theme": { "dark": "trve", "light": "bone", "mode": "auto" },
    \\  "keys": {
    \\    "mod": "alt",
    \\    "root": { "mod+t": "pane.open" }
    \\  },
    \\  "floats": { "presets": { "user.big": { "width": "80%", "height": "80%" } } },
    \\  "rules": [
    \\    { "when": { "app": "lazygit" }, "layer": "float", "float": "user.big" }
    \\  ],
    \\  "autostart": {
    \\    "exec": [ { "argv": ["my-desktop", "serve"], "cwd": "~" } ],
    \\    "sessions": [
    \\      { "name": "main", "workspaces": [
    \\        { "name": "code", "tree": { "axis": "cols", "ratio": 6000, "children": [
    \\          { "argv": ["nvim"] },
    \\          { "axis": "rows", "children": [ { "argv": ["zsh"] }, { "argv": ["htop"] } ] }
    \\        ] } }
    \\      ] }
    \\    ]
    \\  }
    \\}
;

test "json: the platform example parses, recursive split tree included" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c = try json.parse(Config, arena.allocator(), example, null);
    try std.testing.expectEqualStrings("alt", c.keys.mod);
    try std.testing.expectEqualStrings("pane.open", c.keys.root.get("mod+t").?);
    try std.testing.expectEqualStrings("80%", c.floats.presets.get("user.big").?.width);
    try std.testing.expectEqual(Layer.float, c.rules[0].layer.?);
    try std.testing.expectEqualStrings("lazygit", c.rules[0].when.app.?);
    try std.testing.expectEqual(@as(?[]const u8, null), c.rules[0].when.title);
    try std.testing.expectEqualStrings("~", c.autostart.exec[0].cwd.?);
    const tree = c.autostart.sessions[0].workspaces[0].tree.?;
    try std.testing.expectEqual(Axis.cols, tree.axis.?);
    try std.testing.expectEqual(@as(u16, 6000), tree.ratio.?);
    try std.testing.expectEqualStrings("nvim", tree.children[0].argv[0]);
    try std.testing.expectEqual(Axis.rows, tree.children[1].axis.?);
    try std.testing.expectEqualStrings("htop", tree.children[1].children[1].argv[0]);
}

const Kinds = struct {
    flag: bool = false,
    count: u32 = 0,
    offset: i16 = 0,
    scale: f64 = 1,
    name: []const u8 = "",
    mode: Mode = .auto,
    maybe: ?u8 = null,
    absent: ?u8 = null,
    list: []const []const u8 = &.{},
    nested: struct { on: bool = true } = .{},
    presets: cfg.Map(Preset) = .{},
    env: cfg.StringMap = .{},
    args: cfg.RawObject = .{},
    tree: Tree = .{},
};

test "json: every field kind round-trips write to parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value: Kinds = .{
        .flag = true,
        .count = 4_000_000_000,
        .offset = -12,
        .scale = 1.5,
        .name = "say \"hi\"\n",
        .mode = .light,
        .maybe = 7,
        .list = &.{ "a", "b" },
        .nested = .{ .on = false },
        .presets = .{
            .entries = &.{
                .{ .name = "z.last", .value = .{ .width = "10%" } },
                .{ .name = "a", .value = .{} },
            },
        },
        .env = .{
            .entries = &.{ .{ .name = "PATH", .value = "/bin" }, .{ .name = "A", .value = "" } },
        },
        .args = try json.parseValue(
            cfg.RawObject,
            a,
            "{\"pane\": 3, \"focus\": true, \"tags\": [\"x\", null]}",
            null,
        ),
        .tree = .{
            .axis = .cols,
            .children = &.{
                .{ .argv = &.{"nvim"} },
                .{ .axis = .rows, .ratio = 2, .children = &.{.{}} },
            },
        },
    };

    const text = try json.writeAlloc(Kinds, a, value);
    try std.testing.expectEqualStrings(
        \\{
        \\  "flag": true,
        \\  "count": 4000000000,
        \\  "offset": -12,
        \\  "scale": 1.5,
        \\  "name": "say \"hi\"\n",
        \\  "mode": "light",
        \\  "maybe": 7,
        \\  "list": [
        \\    "a",
        \\    "b"
        \\  ],
        \\  "nested": {
        \\    "on": false
        \\  },
        \\  "presets": {
        \\    "z.last": {
        \\      "width": "10%",
        \\      "height": "50%"
        \\    },
        \\    "a": {
        \\      "width": "50%",
        \\      "height": "50%"
        \\    }
        \\  },
        \\  "env": {
        \\    "PATH": "/bin",
        \\    "A": ""
        \\  },
        \\  "args": {
        \\    "pane": 3,
        \\    "focus": true,
        \\    "tags": [
        \\      "x",
        \\      null
        \\    ]
        \\  },
        \\  "tree": {
        \\    "axis": "cols",
        \\    "argv": [],
        \\    "children": [
        \\      {
        \\        "argv": [
        \\          "nvim"
        \\        ],
        \\        "children": []
        \\      },
        \\      {
        \\        "axis": "rows",
        \\        "ratio": 2,
        \\        "argv": [],
        \\        "children": [
        \\          {
        \\            "argv": [],
        \\            "children": []
        \\          }
        \\        ]
        \\      }
        \\    ]
        \\  }
        \\}
    , text);

    const back = try json.parse(Kinds, a, text, null);
    try std.testing.expectEqualStrings(text, try json.writeAlloc(Kinds, a, back));
    try std.testing.expectEqual(@as(?u8, null), back.absent);
    try std.testing.expectEqualStrings("z.last", back.presets.entries[0].name);
    try std.testing.expectEqual(@as(i64, 3), back.args.object.get("pane").?.integer);
}

fn expectFailure(
    comptime T: type,
    text: []const u8,
    kind: json.Diagnostic.Kind,
    key: []const u8,
    line: usize,
) !json.Diagnostic {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: json.Diagnostic = .{};
    try std.testing.expectError(error.InvalidJson, json.parse(T, arena.allocator(), text, &d));
    try std.testing.expectEqual(kind, d.kind);
    try std.testing.expectEqualStrings(key, d.key);
    try std.testing.expectEqual(line, d.line);
    d.key = "";
    d.expected = "";
    return d;
}

test "json: errors carry the key path and the key's line" {
    _ = try expectFailure(
        Config,
        "{\n  \"theme\": {\n    \"colour\": \"red\"\n  }\n}",
        .unknown_key,
        "theme.colour",
        3,
    );

    const wrong = try expectFailure(Config,
        \\{ "rules": [
        \\  { "layer": "tile" },
        \\  { "when": { "app": "x" },
        \\    "layer": 5 }
        \\] }
    , .wrong_type, "rules.1.layer", 4);

    try std.testing.expectEqual(@as(usize, 5), wrong.column);
    _ = try expectFailure(
        Config,
        "{\"theme\": {\"dark\": \"a\",\n \"dark\": \"b\"}}",
        .duplicate_key,
        "theme.dark",
        2,
    );

    _ = try expectFailure(
        Config,
        "{\"floats\": {\"presets\": {\n\"user.big\": {\"width\": 80}}}}",
        .wrong_type,
        "floats.presets.\"user.big\".width",
        2,
    );

    _ = try expectFailure(
        Config,
        "{\"floats\": {\"presets\": {\"a\": {}, \"a\": {}}}}",
        .duplicate_key,
        "floats.presets.\"a\"",
        1,
    );

    _ = try expectFailure(
        Config,
        "{\"autostart\": {\"exec\": [\n{\"cwd\": \"~\"}]}}",
        .missing_key,
        "autostart.exec.0.argv",
        2,
    );

    _ = try expectFailure(
        Config,
        "{\"rules\": [{\"layer\": \"floating\"}]}",
        .wrong_type,
        "rules.0.layer",
        1,
    );

    _ = try expectFailure(Kinds, "{\"count\": -1}", .out_of_range, "count", 1);
    _ = try expectFailure(Kinds, "{\"count\": 99999999999999999999999}", .out_of_range, "count", 1);
    _ = try expectFailure(Kinds, "{\"count\": 1.5}", .wrong_type, "count", 1);
    _ = try expectFailure(Kinds, "{\"args\": {\"a\": 1, \"a\": 2}}", .duplicate_key, "args.a", 1);
    _ = try expectFailure(Kinds, "{\"env\": {\"\": \"x\"}}", .invalid_name, "env.\"\"", 1);
    _ = try expectFailure(
        Kinds,
        "{\"tree\": {\"$schema\": \"x\"}}",
        .unknown_key,
        "tree.$schema",
        1,
    );

    _ = try expectFailure(Kinds, "{\"$schema\": 1}", .wrong_type, "$schema", 1);
}

test "json: a syntax error gives line and column" {
    const d = try expectFailure(Config, "{\n  \"theme\": {\"dark\": \"a\",}\n}", .syntax, "", 2);
    try std.testing.expectEqual(@as(usize, 25), d.column);
    _ = try expectFailure(Config, "{\"theme\": {}} x", .syntax, "", 1);
    _ = try expectFailure(Config, "", .syntax, "", 1);
    var deep: [15 * 100]u8 = undefined;
    for (0..100) |i| @memcpy(deep[i * 15 ..][0..15], "{\"children\": [ ");
    _ = try expectFailure(Tree, &deep, .too_deep, "", 1);
}

test "json: a root $schema is allowed; single values parse, unquoted for strings and enums" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try json.parse(
        Config,
        a,
        "{\"$schema\": \"./schema.json\", \"theme\": {\"mode\": \"dark\"}}",
        null,
    );
    try std.testing.expectEqual(Mode.dark, c.theme.mode);
    try std.testing.expectEqual(Mode.light, try json.parseValue(Mode, a, "light", null));
    try std.testing.expectEqual(Mode.light, try json.parseValue(Mode, a, "\"light\"", null));
    try std.testing.expectEqualStrings(
        "bone",
        (try json.parseValue(?[]const u8, a, " bone\n", null)).?,
    );
    try std.testing.expectEqual(@as(u32, 600), try json.parseValue(u32, a, "600", null));
    const list = try json.parseValue([]const []const u8, a, "[\"a\",\"b\"]", null);
    try std.testing.expectEqualStrings("b", list[1]);
    const preset = try json.parseValue(Preset, a, "{\"width\":\"60%\"}", null);
    try std.testing.expectEqualStrings("60%", preset.width);
    try std.testing.expectEqualStrings("50%", preset.height);
    var d: json.Diagnostic = .{};
    try std.testing.expectError(error.InvalidJson, json.parseValue(Mode, a, "bright", &d));
    try std.testing.expectEqualStrings("one of auto, dark, light", d.expected);
}
