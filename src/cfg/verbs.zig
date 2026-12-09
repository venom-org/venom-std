//! The shared config verbs: their declarations, including refinement error
//! data, and the handlers a `Store` runs for them (`Store.call`), one per verb.

const std = @import("std");
const proto = @import("proto");
const s = proto.schema;

const data: s.Type = .{ .kind = .object, .fields = &.{
    .{ .name = "param", .summary = "Parameter name", .type = s.string, .required = true },
    .{
        .name = "key",
        .summary = "Dotted config field path, empty for root",
        .type = s.string,
        .required = true,
    },
    .{
        .name = "source",
        .summary = "Config file that failed, when one did: defaults, user or a product-named " ++
            "overlay (e.g. workspace, repo)",
        .type = s.string,
    },
    .{ .name = "path", .summary = "Path of the failing file", .type = s.string },
    .{
        .name = "line",
        .summary = "1-based line in the failing file: of the offending byte for a syntax error, " ++
            "of the key otherwise",
        .type = .{ .kind = .integer, .min = 1 },
    },
    .{
        .name = "column",
        .summary = "1-based byte column on that line",
        .type = .{ .kind = .integer, .min = 1 },
    },
    .{
        .name = "why",
        .summary = "Why the value failed, in plain words: unknown key, duplicate key, expected " ++
            "<what the key takes>, not valid JSON, ...",
        .type = s.string,
    },
} };

const activation_data: s.Type = .{ .kind = .object, .fields = &.{
    .{
        .name = "reason",
        .summary = "Redacted cleanup failure category",
        .type = .{ .kind = .string, .choices = &.{ "io", "unsafe_store", "limit", "other" } },
        .required = true,
    },
    .{
        .name = "partial",
        .summary = "Effects may have completed and are not rolled back",
        .type = s.boolean,
        .required = true,
    },
} };

const errors = &[_]s.ErrorDecl{
    .{
        .code = "invalid_params.config_json",
        .summary = "Malformed JSON, or a value of the wrong type or an unknown key",
        .data = data,
    },
    .{
        .code = "invalid_params.config_key",
        .summary = "Unknown or invalid dotted object key",
        .data = data,
    },
    .{
        .code = "invalid_params.config_value",
        .summary = "Whole configuration validation failed",
        .data = data,
    },
    .{
        .code = "invalid_params.config_secret",
        .summary = "Secret fields in config files must be references",
        .data = data,
    },
    .{
        .code = "failed.config_activation",
        .summary = "Pre-activation cleanup failed; active config preserved",
        .data = activation_data,
    },
    .{
        .code = "failed.config_io",
        .summary = "Cannot read or atomically replace config, or the file is read-only",
        .data = data,
    },
    .{
        .code = "failed.config_secret_store",
        .summary = "Secret store unavailable or failed",
        .data = data,
    },
};

const content: s.Type = .{
    .kind = .object,
    .fields = &.{
        .{ .name = "content", .summary = "Serialized content", .type = s.string, .required = true },
    },
};

/// builtin, defaults, user, or the name of one of the product's overlays.
const lookup: s.Type = .{ .kind = .object, .fields = &.{
    .{
        .name = "content",
        .summary = "Redacted effective JSON value",
        .type = s.string,
        .required = true,
    },
    .{
        .name = "source",
        .summary = "Highest layer supplying the key: builtin, defaults (defaults.json), user " ++
            "(config.json) or an overlay name (e.g. workspace, repo)",
        .type = s.string,
        .required = true,
    },
    .{ .name = "path", .summary = "File of the overlay named by source", .type = s.string },
    .{
        .name = "sources",
        .summary = "Source of every value under the key",
        .type = .{ .kind = .array, .items = &.{ .kind = .object, .fields = &.{
            .{ .name = "key", .summary = "Dotted value path", .type = s.string, .required = true },
            .{
                .name = "source",
                .summary = "builtin, defaults, user or an overlay name",
                .type = s.string,
                .required = true,
            },
            .{ .name = "path", .summary = "File of the overlay named by source", .type = s.string },
        } } },
        .required = true,
    },
} };

const change: s.Type = .{ .kind = .object, .fields = &.{
    .{
        .name = "changed",
        .summary = "Persisted bytes or active snapshot changed",
        .type = s.boolean,
        .required = true,
    },
    .{
        .name = "restart_required",
        .summary = "Restart-only settings differ",
        .type = s.boolean,
        .required = true,
    },
} };

const unset_result: s.Type = .{ .kind = .object, .fields = &.{
    .{
        .name = "removed",
        .summary = "The file held the key; false when it was already absent",
        .type = s.boolean,
        .required = true,
    },
    .{
        .name = "changed",
        .summary = "Persisted bytes changed",
        .type = s.boolean,
        .required = true,
    },
    .{
        .name = "restart_required",
        .summary = "Restart-only settings differ",
        .type = s.boolean,
        .required = true,
    },
} };

pub const verbs = [_]s.Verb{
    .{
        .name = "config.get",
        .summary = "Read redacted effective JSON (builtin < defaults.json < config.json < " ++
            "overlays) and each value's source",
        .grant = .read,
        .params = &.{
            .{
                .name = "key",
                .summary = "Dotted field path; empty reads all",
                .type = s.string,
                .default = "\"\"",
            },
        },
        .result = lookup,
        .errors = errors,
    },
    .{
        .name = "config.set",
        .summary = "Validate a JSON value and atomically rewrite the product's config file with " ++
            "it (the user file unless it picks an overlay) without reloading",
        .grant = .admin,
        .resource = "config:root",
        .params = &.{
            .{
                .name = "key",
                .summary = "Dotted object field path; map entry names may be quoted (a.\"b.c\".d)",
                .type = s.string,
                .required = true,
            },
            .{
                .name = "value",
                .summary = "One JSON value; for a string or enum key, text without a leading " ++
                    "quote is the string itself",
                .type = s.string,
                .required = true,
            },
        },
        .result = change,
        .errors = errors,
    },
    .{
        .name = "config.unset",
        .summary = "Remove a key from the product's config file (the user file unless it picks " ++
            "an overlay) so its value falls back to the layers below; an object left empty goes " ++
            "too. Atomic, without reloading",
        .grant = .admin,
        .resource = "config:root",
        .params = &.{
            .{
                .name = "key",
                .summary = "Dotted object field path; map entry names may be quoted (a.\"b.c\".d)",
                .type = s.string,
                .required = true,
            },
        },
        .result = unset_result,
        .errors = errors,
    },
    .{
        .name = "config.check",
        .summary = "Validate defaults.json, config.json and overlays without changing active state",
        .grant = .read,
        .result = .{
            .kind = .object,
            .fields = &.{
                .{
                    .name = "valid",
                    .summary = "Configuration is valid",
                    .type = s.boolean,
                    .required = true,
                },
            },
        },
        .errors = errors,
    },
    .{
        .name = "config.reload",
        .summary = "Apply validated hot settings; preserve restart-only values",
        .grant = .admin,
        .resource = "config:root",
        .result = change,
        .errors = errors,
    },
    .{
        .name = "config.schema",
        .summary = "Describe the config file as JSON Schema, with field policies",
        .grant = .read,
        .result = content,
        .errors = errors,
    },
};

pub fn merge(comptime model: s.Schema) s.Schema {
    return mergeWith(model, .{});
}

/// A product validation code for the shared config verbs, e.g.
/// `invalid_params.key_conflict`. Its data is the shared config
/// error data (`param`, `key`, `source`, `path`), like `config_value`.
pub const ErrorCode = struct { code: []const u8, summary: []const u8 };

pub const MergeOptions = struct {
    /// Extra `invalid_params.*` codes that a product's `validate` or
    /// `validate_layer` hook may return (`cfg.Validation.code`). They are
    /// declared on `config.get`, `config.set`, `config.unset`,
    /// `config.check` and `config.reload`, the verbs that validate the
    /// configuration.
    errors: []const ErrorCode = &.{},
    /// Extra params on `config.get` and `config.set`, e.g. venom's
    /// `--workspace` and `--repo`, after the shared ones. They must be optional
    /// with no default: absent means the store's own scope. The shared handler
    /// ignores them, so the product must route these two verbs to its own
    /// handler (see `Store.bindings`) and call the store when none is given.
    scope_params: []const s.Field = &.{},
    /// What those params can fail with, on `config.get` and `config.set` only,
    /// after every other error. Each brings its own data.
    scope_errors: []const s.ErrorDecl = &.{},
};

/// `merge` plus product-declared validation codes and scope params. With no
/// options the result (and so the schema digest) equals `merge(model)`.
pub fn mergeWith(comptime model: s.Schema, comptime options: MergeOptions) s.Schema {
    @setEvalBranchQuota(100_000);
    for (model.verbs) |v| for (verbs) |shared| if (std.mem.eql(
        u8,
        v.name,
        shared.name,
    )) @compileError(
        "product cannot override shared config verbs",
    );

    if (options.errors.len == 0 and
        options.scope_params.len == 0 and
        options.scope_errors.len == 0)
    {
        const all = model.verbs[0..model.verbs.len].* ++ verbs;
        var out = model;
        out.verbs = &all;
        return out;
    }

    var extra: [options.errors.len]s.ErrorDecl = undefined;
    for (options.errors, &extra, 0..) |e, *out, i| {
        if (!std.mem.startsWith(u8, e.code, "invalid_params."))
            @compileError(
                "cfg: product config error '" ++ e.code ++ "' must be in the invalid_params class",
            );
        for (errors) |shared| if (std.mem.eql(u8, shared.code, e.code)) @compileError(
            "cfg: product config error '" ++ e.code ++ "' is already a shared config error",
        );
        for (options.errors[0..i]) |prev| if (std.mem.eql(u8, prev.code, e.code)) @compileError(
            "cfg: duplicate product config error '" ++ e.code ++ "'",
        );
        out.* = .{ .code = e.code, .summary = e.summary, .data = data };
    }

    const validating = errors.* ++ extra;
    for (options.scope_errors, 0..) |e, i| {
        for (validating) |other| if (std.mem.eql(u8, other.code, e.code)) @compileError(
            "cfg: scope error '" ++ e.code ++ "' is already a config error",
        );
        for (options.scope_errors[0..i]) |prev| if (std.mem.eql(
            u8,
            prev.code,
            e.code,
        )) @compileError(
            "cfg: duplicate scope error '" ++ e.code ++ "'",
        );
    }

    for (options.scope_params, 0..) |p, i| {
        if (p.required or p.default != null)
            @compileError("cfg: scope param '" ++ p.name ++ "' must be optional with no default");
        if (std.mem.eql(u8, p.name, "key") or std.mem.eql(u8, p.name, "value"))
            @compileError("cfg: scope param '" ++ p.name ++ "' is a shared config param");
        for (options.scope_params[0..i]) |prev| if (std.mem.eql(
            u8,
            prev.name,
            p.name,
        )) @compileError(
            "cfg: duplicate scope param '" ++ p.name ++ "'",
        );
    }

    const scoped = validating ++ options.scope_errors[0..options.scope_errors.len].*;
    var shared = verbs;
    for (&shared) |*v| {
        if (std.mem.eql(u8, v.name, "config.schema")) continue;
        if (std.mem.eql(u8, v.name, "config.get") or std.mem.eql(u8, v.name, "config.set")) {
            const params = v.params[0..v.params.len].* ++
                options.scope_params[0..options.scope_params.len].*;
            v.params = &params;
            v.errors = &scoped;
        } else v.errors = &validating;
    }

    const merged = shared;
    const all = model.verbs[0..model.verbs.len].* ++ merged;
    var out = model;
    out.verbs = &all;
    return out;
}

/// A shared config verb, as `Store.call` runs it.
pub const Verb = enum {
    get,
    set,
    unset,
    check,
    reload,
    schema,

    const names: std.StaticStringMap(Verb) = .initComptime(.{
        .{ "config.get", .get },
        .{ "config.set", .set },
        .{ "config.unset", .unset },
        .{ "config.check", .check },
        .{ "config.reload", .reload },
        .{ "config.schema", .schema },
    });

    /// `Store.bindings` binds the names in `verbs` only; any other name runs
    /// as `config.reload`.
    pub fn of(name: []const u8) Verb {
        return names.get(name) orelse .reload;
    }

    pub fn right(verb: Verb) proto.grants.Right {
        return switch (verb) {
            .set, .unset, .reload => .admin,
            .get, .check, .schema => .read,
        };
    }

    /// Whether the verb writes a file: its failures are in a candidate that
    /// is not on disk.
    pub fn writes(verb: Verb) bool {
        return verb == .set or verb == .unset;
    }

    /// The param a failure names: `key` or `value`, or none.
    fn param(verb: Verb, code: []const u8) []const u8 {
        return switch (verb) {
            .set => if (std.mem.eql(u8, code, "invalid_params.config_key")) "key" else "value",
            .get, .unset => "key",
            .check, .reload, .schema => "",
        };
    }
};

/// Runs `verb` on `store`, a `Store`.
pub fn run(store: anytype, verb: Verb, c: *proto.Call) !void {
    switch (verb) {
        .get => return get(store, c),
        .schema => return c.ok(.{ .content = try store.schema(c.arena()) }),
        .check => {
            try store.check();
            return c.ok(.{ .valid = true });
        },
        .set => return c.ok(try store.set(c.str("key").?, c.str("value").?)),
        .unset => return c.ok(try store.unset(c.str("key").?)),
        .reload => return c.ok(try store.reload()),
    }
}

fn get(store: anytype, c: *proto.Call) !void {
    const a = c.arena();
    const found = try store.lookup(a, c.str("key").?);
    const Item = struct { key: []const u8, source: []const u8, path: ?[]const u8 };
    const items = try a.alloc(Item, found.sources.len);
    for (found.sources, items) |e, *item| item.* = .{
        .key = e.key,
        .source = store.sourceName(e.source),
        .path = store.sourcePath(e.source),
    };
    return c.ok(.{
        .content = found.content,
        .source = store.sourceName(found.source),
        .path = store.sourcePath(found.source),
        .sources = items,
    });
}

/// Replies with `store.failure`, after `verb` failed with error.InvalidConfig.
pub fn fail(store: anytype, verb: Verb, c: *proto.Call) !void {
    const failure = &store.failure;
    if (std.mem.eql(u8, failure.code, "failed.config_activation")) {
        const activation = store.activation_failure.?;
        return c.fail(
            failure.code,
            "configuration activation failed",
            .{ .reason = @tagName(activation.reason), .partial = activation.partial },
        );
    }
    const param = verb.param(failure.code);
    const message = "configuration operation failed";
    const line: ?usize = if (failure.line == 0) null else failure.line;
    const column: ?usize = if (failure.column == 0) null else failure.column;
    const why: ?[]const u8 = if (failure.why_length == 0) null else failure.why();
    const source = failure.source orelse return c.fail(
        failure.code,
        message,
        .{ .param = param, .key = failure.key(), .why = why },
    );
    return c.fail(failure.code, message, .{
        .param = param,
        .key = failure.key(),
        .source = store.sourceName(source),
        .path = store.filePath(source),
        .line = line,
        .column = column,
        .why = why,
    });
}
