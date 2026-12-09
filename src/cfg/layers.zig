//! The layer merge of a config store. Each file is parsed into a JSON tree
//! and walked against the config type at comptime: struct fields merge
//! recursively, Map keys merge per entry name, other values are replaced by
//! the higher layer. Every value of every layer is type-checked, so an invalid
//! defaults file fails like an invalid user file, with the failing key, file
//! and position. The result is JSON text: canonical for a file, compact for
//! parsing into the type. Also how a typed value is written back as JSON, and
//! which layer a key's value comes from. Reads no file and holds no state: the
//! store owns both.

const std = @import("std");
const cfg = @import("root.zig");
const json = @import("json.zig");
const keys = @import("key.zig");
const reflect = @import("reflect.zig");
const fields = reflect.fields;
const join = reflect.join;
const isMap = reflect.isMap;
const isTable = reflect.isTable;
const Failure = cfg.Failure;
const Source = cfg.Source;
const SourceEntry = cfg.SourceEntry;
const validReference = cfg.reference.valid;

/// The merge of `T` with `policies`, for `Store(T, policies)`.
pub fn Layers(comptime T: type, comptime policies: []const cfg.FieldPolicy) type {
    return struct {
        /// The builtin layer, defaults.json, config.json and every overlay.
        pub const max_layers = 2 + cfg.max_overlays;

        pub const Layer = struct {
            /// builtin: a Map field's Zig default entries, the lowest layer;
            /// file: a config file; input: a `config set` value.
            tag: enum { builtin, file, input },
            /// The reported source; for input, the file `config set` writes.
            layer: Source,
            text: []const u8,
            root: json.Node,

            fn reported(self: *const Layer) Source {
                return self.layer;
            }

            fn file(self: *const Layer) ?Source {
                return if (self.tag == .builtin) null else self.layer;
            }

            pub fn ref(self: *const Layer) Ref {
                return .{ .layer = self, .node = self.root, .at = self.root.offset };
            }
        };

        pub const Ref = struct {
            layer: *const Layer,
            node: json.Node,
            /// Where errors in this value are reported: its key, or the value
            /// itself in an array and at the root.
            at: usize,
        };

        /// Layer memory lives in the scratch arena `s`; nothing to free.
        pub fn parseLayer(
            failure: *Failure,
            s: std.mem.Allocator,
            tag: @FieldType(Layer, "tag"),
            layer: Source,
            bytes: []const u8,
        ) !Layer {
            var d: json.Diagnostic = .{};
            const tree = json.parseTree(s, bytes, &d) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidJson => return failure.set(
                    "invalid_params.config_json",
                    "",
                    if (tag == .file) layer else null,
                    .{ .line = d.line, .column = d.column },
                    d,
                ),
            };
            return .{ .tag = tag, .layer = layer, .text = bytes, .root = tree };
        }

        const Merge = struct {
            failure: *Failure,
            s: std.mem.Allocator,
            jw: *std.json.Stringify,
            /// `config set`: at this key only the highest layer counts.
            replace: ?[]const u8,
            /// The `config set` key as given to set, for error data.
            report: ?[]const u8,
            sources: ?*std.ArrayList(SourceEntry),
            /// Off while `config set` rewrites the user file, so set can
            /// repair a plaintext secret; the effective config is checked.
            secrets: bool = true,
            /// file: what a config file holds (no null, `$schema` kept);
            /// internal: what `json.parse` reads into T (builtin Map entries
            /// included).
            form: Form,
            /// Key of the value being merged; map entry names quoted.
            key: std.ArrayList(u8) = .empty,
            const Form = enum { file, internal };

            fn push(m: *Merge, name: []const u8, quoted: bool) !usize {
                const len = m.key.items.len;
                if (len > 0) try m.key.append(m.s, '.');
                if (quoted)
                    try m.key.print(m.s, "\"{s}\"", .{name})
                else
                    try m.key.appendSlice(m.s, name);
                return len;
            }

            fn pushIndex(m: *Merge, index: usize) !usize {
                const len = m.key.items.len;
                if (len > 0) try m.key.append(m.s, '.');
                try m.key.print(m.s, "{d}", .{index});
                return len;
            }

            fn pop(m: *Merge, len: usize) void {
                m.key.shrinkRetainingCapacity(len);
            }

            fn failFile(
                m: *Merge,
                r: Ref,
                code: []const u8,
                key: []const u8,
                pos: json.Position,
                why: ?json.Diagnostic,
            ) error{InvalidConfig} {
                // Errors in a `config set` value are reported on the set key.
                if (r.layer.tag == .input)
                    return m.failure.set(
                        code,
                        m.report.?,
                        null,
                        null,
                        why,
                    );
                const file = r.layer.file();
                return m.failure.set(
                    code,
                    key,
                    file,
                    if (file != null) pos else null,
                    why,
                );
            }

            fn fail(
                m: *Merge,
                r: Ref,
                code: []const u8,
                at: usize,
                why: ?json.Diagnostic,
            ) error{InvalidConfig} {
                return m.failFile(r, code, m.key.items, json.position(r.layer.text, at), why);
            }

            /// An unknown, duplicate or invalid key of an object.
            fn failField(
                m: *Merge,
                r: Ref,
                f: json.Field,
                quoted: bool,
                kind: json.Diagnostic.Kind,
            ) !void {
                _ = try m.push(f.key, quoted);
                return m.fail(r, "invalid_params.config_json", f.offset, .{ .kind = kind });
            }

            fn record(m: *Merge, source: Source) !void {
                if (m.sources) |list| try list.append(
                    m.s,
                    .{ .key = try m.s.dupe(u8, m.key.items), .source = source },
                );
            }

            fn leaf(m: *Merge, comptime V: type, comptime path: []const u8, r: Ref) !V {
                var d: json.Diagnostic = .{};
                const v = json.mapNode(
                    V,
                    m.s,
                    r.layer.text,
                    r.node,
                    r.at,
                    m.key.items,
                    &d,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.InvalidJson => return m.failFile(
                        r,
                        "invalid_params.config_json",
                        d.key,
                        .{ .line = d.line, .column = d.column },
                        d,
                    ),
                };
                if (comptime secretPath(path))
                    if (m.secrets and v.len != 0 and !validReference(v))
                        return m.fail(r, "invalid_params.config_secret", r.at, null);
                return v;
            }

            fn value(
                m: *Merge,
                comptime V: type,
                comptime path: []const u8,
                all: []const Ref,
                name: ?[]const u8,
            ) anyerror!void {
                if (comptime isMap(V)) return m.mapped(V, path, all, null, name);
                var refs = all;
                if (m.replace) |key| if (std.mem.eql(u8, key, m.key.items)) {
                    refs = all[all.len - 1 ..];
                };
                if (comptime !isTable(V)) {
                    var top: V = undefined;
                    for (refs) |r| top = try m.leaf(V, path, r);
                    // A file never holds null: an absent key means the same.
                    if (comptime @typeInfo(V) == .optional)
                        if (m.form == .file and top == null) return;
                    if (name) |n| try m.jw.objectField(n);
                    try m.jw.write(top);
                    return m.record(refs[refs.len - 1].layer.reported());
                }
                var schema_url: ?[]const u8 = null;
                for (refs) |r| {
                    const object = switch (r.node.data) {
                        .object => |o| o,
                        else => return m.fail(
                            r,
                            "invalid_params.config_json",
                            r.at,
                            .{ .kind = .wrong_type, .expected = "an object" },
                        ),
                    };
                    for (object, 0..) |f, i| {
                        for (object[0..i]) |g| if (std.mem.eql(
                            u8,
                            f.key,
                            g.key,
                        )) return m.failField(
                            r,
                            f,
                            false,
                            .duplicate_key,
                        );
                        if (reflect.hasField(V, f.key)) continue;
                        // A config file may name its schema.
                        if (path.len == 0 and
                            std.mem.eql(u8, f.key, "$schema") and
                            f.value.data == .string)
                        {
                            schema_url = f.value.data.string;
                            continue;
                        }
                        return m.failField(r, f, false, .unknown_key);
                    }
                }
                if (name) |n| try m.jw.objectField(n);
                try m.jw.beginObject();
                if (m.form == .file) if (schema_url) |url| {
                    try m.jw.objectField("$schema");
                    try m.jw.write(url);
                };
                inline for (comptime fields(V)) |f| {
                    // builtin (Map entries only) < defaults < user < overlays.
                    var child: [max_layers + 1]Ref = undefined;
                    var n: usize = 0;
                    for (refs) |r| for (r.node.data.object) |x| if (std.mem.eql(
                        u8,
                        x.key,
                        f.name,
                    )) {
                        child[n] = .{ .layer = r.layer, .node = x.value, .at = x.offset };
                        n += 1;
                    };
                    if (n > 0) {
                        const len = try m.push(f.name, false);
                        if (comptime isMap(f.type)) {
                            const builtin: ?*const f.type = if (f.default_value_ptr) |p|
                                @ptrCast(@alignCast(p))
                            else
                                null;
                            try m.mapped(f.type, join(path, f.name), child[0..n], builtin, f.name);
                        } else try m.value(f.type, join(path, f.name), child[0..n], f.name);
                        m.pop(len);
                    }
                }
                try m.jw.endObject();
            }

            /// Map merge: entries merge per name across layers (builtin Zig
            /// default entries < defaults < user < overlays); within one name the value
            /// merges like any value of its type (struct fields one by one).
            /// New names keep first-seen order.
            fn mapped(
                m: *Merge,
                comptime V: type,
                comptime path: []const u8,
                all: []const Ref,
                builtin: ?*const V,
                name: ?[]const u8,
            ) !void {
                const E = V.cfg_map_value;
                var refs = all;
                // Builtin entries seed only the effective config, never a file.
                var seed = if (m.form == .internal) builtin else null;
                if (m.replace) |key| if (std.mem.eql(u8, key, m.key.items)) {
                    refs = all[all.len - 1 ..];
                    seed = null;
                };
                var layers: std.ArrayList(Ref) = .empty;
                if (seed) |b| if (b.entries.len > 0) {
                    var text: std.Io.Writer.Allocating = .init(m.s);
                    var jw = stringifier(&text.writer, .internal);
                    try writeValue(V, b.*, path, .internal, &jw);
                    const layer = try m.s.create(Layer);
                    layer.* = try parseLayer(m.failure, m.s, .builtin, .builtin, text.written());
                    try layers.append(m.s, layer.ref());
                };
                try layers.appendSlice(m.s, refs);
                const Slot = struct { name: []const u8, refs: std.ArrayList(Ref) = .empty };
                var slots: std.ArrayList(Slot) = .empty;
                for (layers.items) |r| {
                    const object = switch (r.node.data) {
                        .object => |o| o,
                        else => return m.fail(
                            r,
                            "invalid_params.config_json",
                            r.at,
                            .{ .kind = .wrong_type, .expected = "an object" },
                        ),
                    };
                    for (object, 0..) |f, i| {
                        for (object[0..i]) |g| if (std.mem.eql(
                            u8,
                            f.key,
                            g.key,
                        )) return m.failField(
                            r,
                            f,
                            true,
                            .duplicate_key,
                        );
                        if (!keys.validName(f.key)) return m.failField(r, f, true, .invalid_name);
                        const child: Ref = .{ .layer = r.layer, .node = f.value, .at = f.offset };
                        const slot = for (slots.items) |*slot| {
                            if (std.mem.eql(u8, slot.name, f.key)) break slot;
                        } else blk: {
                            try slots.append(m.s, .{ .name = f.key });
                            break :blk &slots.items[slots.items.len - 1];
                        };
                        try slot.refs.append(m.s, child);
                    }
                }
                const saved = m.sources;
                defer m.sources = saved;
                var top: Source = if (refs.len > 0)
                    refs[refs.len - 1].layer.reported()
                else
                    .builtin;
                if (slots.items.len > 0) top = .builtin;
                if (name) |n| try m.jw.objectField(n);
                try m.jw.beginObject();
                for (slots.items) |slot| {
                    const len = try m.push(slot.name, true);
                    // Only the entry is a source, not the keys inside it.
                    m.sources = null;
                    try m.value(E, comptime join(path, "*"), slot.refs.items, slot.name);
                    m.sources = saved;
                    var source: Source = .builtin;
                    for (slot.refs.items) |r| source = source.max(r.layer.reported());
                    try m.record(source);
                    m.pop(len);
                    top = top.max(source);
                }
                try m.jw.endObject();
                return m.record(top);
            }
        };

        pub fn mergeText(
            failure: *Failure,
            s: std.mem.Allocator,
            refs: []const Ref,
            replace: ?[]const u8,
            sources: ?*std.ArrayList(SourceEntry),
            form: Merge.Form,
        ) ![]const u8 {
            var out: std.Io.Writer.Allocating = .init(s);
            var jw = stringifier(&out.writer, if (form == .file) .file else .internal);
            var m: Merge = .{
                .failure = failure,
                .s = s,
                .jw = &jw,
                .replace = replace,
                .report = replace,
                .sources = sources,
                .secrets = sources != null,
                .form = form,
            };
            m.value(T, "", refs, null) catch |err| return if (err == error.WriteFailed)
                error.OutOfMemory
            else
                err;
            return out.written();
        }

        pub fn renderAt(
            comptime V: type,
            value: V,
            key: []const u8,
            comptime path: []const u8,
            mode: WriteMode,
            jw: *std.json.Stringify,
        ) anyerror!bool {
            if (key.len == 0) {
                try writeValue(V, value, path, mode, jw);
                return true;
            }
            if (comptime isMap(V)) {
                const seg = keys.splitName(key) orelse return false;
                for (value.entries) |e| if (std.mem.eql(u8, e.name, seg.name)) return renderAt(
                    V.cfg_map_value,
                    e.value,
                    seg.rest,
                    join(path, "*"),
                    mode,
                    jw,
                );
                return false;
            }
            if (comptime isTable(V)) {
                const dot = std.mem.indexOfScalar(u8, key, '.');
                const head = key[0 .. dot orelse key.len];
                inline for (fields(V)) |f| if (std.mem.eql(u8, head, f.name)) {
                    if (dot != null and dot.? + 1 == key.len) return false;
                    return renderAt(
                        f.type,
                        @field(value, f.name),
                        if (dot) |d| key[d + 1 ..] else "",
                        join(path, f.name),
                        mode,
                        jw,
                    );
                };
            }
            return false;
        }

        /// redacted: `config get` and snapshots, indented, without null;
        /// internal: compact, every value, for comparing and parsing back.
        /// file is how the merge writes a config file.
        pub const WriteMode = enum { redacted, internal, file };

        pub fn stringifier(w: *std.Io.Writer, mode: WriteMode) std.json.Stringify {
            return .{
                .writer = w,
                .options = .{
                    .whitespace = if (mode == .internal) .minified else .indent_2,
                    .emit_null_optional_fields = mode == .internal,
                },
            };
        }

        pub fn writeValue(
            comptime V: type,
            value: V,
            comptime path: []const u8,
            mode: WriteMode,
            jw: *std.json.Stringify,
        ) anyerror!void {
            if (mode == .redacted and comptime secretPath(path))
                return jw.write(@as([]const u8, "<redacted>"));
            if (comptime isMap(V)) {
                try jw.beginObject();
                for (value.entries) |e| {
                    try jw.objectField(e.name);
                    try writeValue(V.cfg_map_value, e.value, comptime join(path, "*"), mode, jw);
                }
                return jw.endObject();
            }
            if (comptime !isTable(V)) return jw.write(value);
            try jw.beginObject();
            inline for (comptime fields(V)) |f| {
                const v = @field(value, f.name);
                const absent = if (comptime @typeInfo(f.type) == .optional) mode != .internal and
                    v == null else false;
                if (!absent) {
                    try jw.objectField(f.name);
                    try writeValue(f.type, v, comptime join(path, f.name), mode, jw);
                }
            }
            try jw.endObject();
        }

        fn secretPath(comptime path: []const u8) bool {
            for (policies) |p| if (p.secret and std.mem.eql(u8, p.key, path)) return true;
            return false;
        }

        /// `config get`: where the value at canonical key `canon` comes from.
        /// The source of each leaf at or under it (a map's entries one by
        /// one), or of the map entry that holds it, and the highest of them.
        pub fn lookup(
            a: std.mem.Allocator,
            sources: []const SourceEntry,
            canon: []const u8,
            content: []const u8,
        ) !cfg.Lookup {
            var list: std.ArrayList(SourceEntry) = .empty;
            var top: Source = .builtin;
            inline for (comptime reflect.leafPaths(T, "")) |leaf| {
                const map = comptime isMap(reflect.keyType(T, leaf));
                if (canon.len == 0 or keys.underKey(leaf, canon)) {
                    const source = for (sources) |e| {
                        if (std.mem.eql(u8, e.key, leaf)) break e.source;
                    } else .builtin;
                    try list.append(a, .{ .key = leaf, .source = source });
                    top = top.max(source);
                    // Entries of a map, as `<map>."name"`.
                    if (map) for (sources) |e| if (std.mem.startsWith(u8, e.key, leaf ++ ".\"")) {
                        try list.append(a, .{ .key = try a.dupe(u8, e.key), .source = e.source });
                    };
                } else if (map and std.mem.startsWith(u8, canon, leaf ++ ".")) {
                    // A key inside one map entry reports that entry's source.
                    const seg = keys.splitName(canon[leaf.len + 1 ..]).?;
                    const entry = canon[0 .. leaf.len + seg.name.len + 3];
                    const source = for (sources) |e| {
                        if (std.mem.eql(u8, e.key, entry)) break e.source;
                    } else .builtin;
                    try list.append(a, .{ .key = try a.dupe(u8, entry), .source = source });
                    top = top.max(source);
                }
            }
            return .{ .content = content, .source = top, .sources = try list.toOwnedSlice(a) };
        }

        /// The highest file layer supplying `key`, a value under it, or a value it is
        /// part of (a by-name entry counts as one value).
        pub fn narrowestFile(sources: []const SourceEntry, key: []const u8) ?Source {
            if (key.len == 0) return null;
            var best: ?Source = null;
            for (sources) |e| {
                if (e.source == .builtin) continue;
                if (!keys.underKey(e.key, key) and !keys.underKey(key, e.key)) continue;
                best = if (best) |b| b.max(e.source) else e.source;
            }
            return best;
        }
    };
}
