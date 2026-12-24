//! Typed configuration in strict JSON files.
//! All operations belong to the daemon reactor. The owner calls watch() from
//! its bounded poll loop; there are no background threads or implicit reloads.
//!
//! This file holds the public types and the `Store`. Around it: `json.zig`
//! (strict JSON and the value types), `reflect.zig` (comptime walks over the
//! config type), `key.zig` (the key grammar), `layers.zig` (the layer merge),
//! `schema.zig` (JSON Schema), `verbs.zig` (the config verbs), `paths.zig`
//! (where the files live) and `reference.zig` (secret references).

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("proto");
const config_verbs = @import("verbs.zig");
const reflect = @import("reflect.zig");
const keys = @import("key.zig");
const json_schema = @import("schema.zig");
const paths = @import("paths.zig");
const Layers = @import("layers.zig").Layers;
const fields = reflect.fields;
const hasMap = reflect.hasMap;

/// Strict JSON for config values: `json.parse`, `json.parseValue`, `json.write`.
pub const json = @import("json.zig");
/// The `secret:<name>` grammar of secret fields; the secrets module imports it.
pub const reference = @import("reference.zig");
pub const Map = json.Map;
pub const StringMap = json.StringMap;
pub const RawObject = json.RawObject;
pub const StringOrObject = json.StringOrObject;
pub const verbs = config_verbs.verbs;
pub const merge = config_verbs.merge;
pub const mergeWith = config_verbs.mergeWith;
pub const MergeOptions = config_verbs.MergeOptions;
pub const ErrorCode = config_verbs.ErrorCode;
pub const configPath = paths.configPath;
pub const absolutePath = paths.absolutePath;
pub const defaultsPaths = paths.defaultsPaths;
pub const freePaths = paths.freePaths;

/// The optional fields annotate the key in `config schema` for agents and
/// settings screens. They only describe: `config set` and `check` enforce the
/// types, and the product's validator must enforce what `pattern`, `format` and
/// the bounds promise. `description` fits any key. `pattern` (an ECMA-262
/// regular expression) and `format` fit string keys, `minimum` and `maximum`
/// (inclusive, and inside what the type holds) fit numeric keys. On an optional
/// or a list they apply to the value or to each element.
pub const FieldPolicy = struct {
    key: []const u8,
    secret: bool = false,
    restart: bool = false,
    description: ?[]const u8 = null,
    pattern: ?[]const u8 = null,
    format: ?[]const u8 = null,
    minimum: ?f64 = null,
    maximum: ?f64 = null,
};

/// Where an effective value comes from: the product's Zig defaults, the
/// read-only `defaults.json` layer, the user's `config.json`, or one of the
/// store's scoped overlay files (`Source.overlay(i)`, see `Overlay`). Layers
/// rank in that order, overlays by index; a higher layer wins per key.
/// Overlay values have no tag name: report them with `Store.sourceName`.
pub const Source = enum(u8) {
    builtin,
    defaults,
    user,
    _,

    pub fn overlay(index: usize) Source {
        std.debug.assert(index < max_overlays);
        return @fromBackingInt(@intCast(3 + index));
    }

    pub fn overlayIndex(self: Source) ?usize {
        const v = @backingInt(self);
        return if (v >= 3) v - 3 else null;
    }

    /// The higher of two layers: the one whose value wins.
    pub fn max(a: Source, b: Source) Source {
        return if (@backingInt(b) > @backingInt(a)) b else a;
    }
};

/// A scoped config file above the user layer (workspace, then repo). The product
/// resolves the paths; the store merges the overlays in order, the last (narrowest)
/// one winning per key, with the same per-key, Map rules and type checks as the other
/// layers. A missing file is an empty layer. `name` is what `config get` and errors
/// report as the source: 1 to 32 bytes of `a-z`, `0-9`, `-` or `_`, unique, and not
/// `builtin`, `defaults` or `user`.
pub const Overlay = struct { name: []const u8, path: []const u8 };
pub const max_overlays = 16;

fn validOverlayName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| if (!std.ascii.isLower(c) and
        !std.ascii.isDigit(c) and
        c != '-' and
        c != '_') return false;
    for ([_][]const u8{
        "builtin",
        "defaults",
        "user",
    }) |r| if (std.mem.eql(u8, name, r)) return false;
    return true;
}

pub const SourceEntry = struct { key: []const u8, source: Source };
/// `config get`: redacted JSON plus the source of the key and of every leaf
/// value under it (by-name keys count as one leaf).
pub const Lookup = struct { content: []const u8, source: Source, sources: []const SourceEntry };

/// A failed product validation. `code` is reported instead of
/// `invalid_params.config_value`; it must be an `invalid_params.*` code the
/// product declared with `mergeWith` (a static string), otherwise
/// `config_value` is reported. `source` names the failing file in the error
/// data; `validate_layer` failures default to the layer being checked.
pub const Validation = struct {
    key: []const u8,
    code: []const u8 = "invalid_params.config_value",
    source: ?Source = null,
    /// Why the value fails, in plain words (`overlaps "g"`), reported as the
    /// error's `why` like the store's own reasons. Copied at once; a reason
    /// longer than `Failure` holds is cut.
    why: ?[]const u8 = null,
};

pub const Change = struct { changed: bool, restart_required: bool };
/// What `config unset` did: `removed` is false when the file did not hold
/// the key.
pub const Unset = struct { removed: bool, changed: bool, restart_required: bool };

/// Fixed-size, content-free diagnostics, safe for config errors and doctor.
/// partial means effects may have occurred, including an unsynced deletion.
/// No paths, terminal text, credentials or raw OS errors cross this boundary.
pub const ActivationFailure = struct {
    reason: enum { io, unsafe_store, limit, other },
    partial: bool = false,
};

/// `secrets.Store` implements this interface: `cfg.SecretStore.init(&store)`.
/// put returns a non-secret stable reference (`secret:<name>`, grammar in
/// `reference`) owned by the supplied arena.
/// Config files store references only; products resolve them through their secret store.
/// put must create an immutable entry, never overwrite a live reference. A
/// later config failure may leave an unreferenced entry for backend GC. The
/// encrypted backend is not implemented yet; absence of an adapter rejects plaintext.
pub const SecretStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        put: *const fn (*anyopaque, Allocator, []const u8, []const u8) anyerror![]const u8,
    };

    pub fn init(impl: anytype) SecretStore {
        const Impl = @typeInfo(@TypeOf(impl)).pointer.child;
        @import("iface").assertImplements(VTable, Impl);
        return .{ .ptr = impl, .vtable = &struct {
            const vt: VTable = .{ .put = put };

            fn put(
                ptr: *anyopaque,
                a: Allocator,
                key: []const u8,
                secret: []const u8,
            ) anyerror![]const u8 {
                return @import("iface").cast(Impl, ptr).put(a, key, secret);
            }
        }.vt };
    }
};

pub const Failure = struct {
    code: []const u8 = "invalid_params.config_value",
    storage: [256]u8 = @splat(0),
    length: usize = 0,
    /// The file that failed, when one did (`defaults`, `user` or an overlay).
    source: ?Source = null,
    /// 1-based position in that file: of the offending byte for a syntax
    /// error, of the key otherwise. 0 when unknown.
    line: usize = 0,
    column: usize = 0,
    /// Why the value failed, in plain words (`unknown key`, `duplicate key`,
    /// `expected an integer`, `not valid JSON`); empty when not known.
    why_storage: [256]u8 = @splat(0),
    why_length: usize = 0,

    pub fn key(self: *const Failure) []const u8 {
        return self.storage[0..self.length];
    }

    pub fn why(self: *const Failure) []const u8 {
        return self.why_storage[0..self.why_length];
    }

    /// Records a failure of `code` at key `at` and returns error.InvalidConfig.
    /// `pos` is null when unknown, `reason` the JSON reader's when it said. For
    /// the store and its layer merge.
    pub fn set(
        self: *Failure,
        code: []const u8,
        at: []const u8,
        source: ?Source,
        pos: ?json.Position,
        reason: ?json.Diagnostic,
    ) error{InvalidConfig} {
        self.* = .{ .code = code, .source = source };
        if (pos) |p| {
            self.line = p.line;
            self.column = p.column;
        }
        self.setKey(at);
        if (reason) |d| self.setWhy(d);
        return error.InvalidConfig;
    }

    fn setKey(self: *Failure, text: []const u8) void {
        self.length = @min(text.len, self.storage.len);
        @memcpy(self.storage[0..self.length], text[0..self.length]);
    }

    /// Sets `why` from a JSON diagnostic; a reason too long is cut.
    fn setWhy(self: *Failure, d: json.Diagnostic) void {
        var w: std.Io.Writer = .fixed(&self.why_storage);
        d.reason(&w) catch {};
        self.why_length = w.end;
    }

    fn setWhyText(self: *Failure, text: []const u8) void {
        self.why_length = @min(text.len, self.why_storage.len);
        @memcpy(self.why_storage[0..self.why_length], text[0..self.why_length]);
    }
};

pub fn Store(comptime T: type, comptime policies: []const FieldPolicy) type {
    comptime {
        @setEvalBranchQuota(100_000);
        reflect.checkMaps(T, false, &.{});
        for (policies, 0..) |p, i| {
            if (p.key.len == 0 or p.key.len > 255) @compileError("cfg: invalid policy key");
            const FT = reflect.keyType(T, p.key);
            if (p.secret and FT != []const u8)
                @compileError("cfg: secret fields must be []const u8 references");
            json_schema.checkAnnotations(p, FT);
            for (policies[0..i]) |q| if (std.mem.eql(u8, p.key, q.key)) @compileError(
                "cfg: duplicate field policy",
            );
        }
    }
    return struct {
        const Self = @This();
        const L = Layers(T, policies);
        const Layer = L.Layer;
        const Ref = L.Ref;

        const Snapshot = struct {
            arena: std.heap.ArenaAllocator,
            value: T,
            hash: u64 = 0,
            sources: []const SourceEntry = &.{},

            fn deinit(self: *Snapshot) void {
                self.arena.deinit();
            }
        };

        /// Synchronous reactor effect, called once per activation (including an
        /// explicit no-op reload for retry). Not called by init, set or check.
        /// The implementation must bound work/I/O by its product limits and
        /// deadline, and report limit on exhaustion. No background continuation.
        /// All product allocations/validation must precede irreversible effects.
        /// On null, enforcement is complete and durable; activation cannot fail.
        /// On failure, active config stays intact; effects are never rolled back.
        /// impl must outlive the store. Values are borrowed only during apply;
        /// do not retain/mutate them or reenter the store/event log, yield the
        /// reactor, or publish events (a log append is already prepared).
        /// Startup retention is the product's responsibility before readiness.
        pub const PreActivate = struct {
            ptr: *anyopaque,
            vtable: *const VTable,
            pub const VTable = struct { apply: *const fn (*anyopaque, T, T) ?ActivationFailure };

            pub fn init(impl: anytype) PreActivate {
                const Impl = @typeInfo(@TypeOf(impl)).pointer.child;
                @import("iface").assertImplements(VTable, Impl);
                return .{ .ptr = impl, .vtable = &struct {
                    const vt: VTable = .{ .apply = apply };

                    fn apply(ptr: *anyopaque, previous: T, candidate: T) ?ActivationFailure {
                        return @import("iface").cast(Impl, ptr).apply(previous, candidate);
                    }
                }.vt };
            }
        };

        pub const Options = struct {
            io: std.Io,
            /// The user's config.json; `config set` writes this file unless
            /// `write` names an overlay.
            path: []const u8,
            /// Read-only defaults candidates (see `defaultsPaths`); the first
            /// existing file is the layer below `path`. Copied by init.
            defaults: []const []const u8 = &.{},
            /// Scoped files above `path`, broadest first (see `Overlay`), at
            /// most `max_overlays`. Copied by init.
            overlays: []const Overlay = &.{},
            /// The file the `config.set` verb (and `set`) writes: `.user` or
            /// `Source.overlay(i)`. `setIn` takes it per call instead.
            write: Source = .user,
            /// Checks the effective (merged) value.
            validate: ?*const fn (T) ?Validation = null,
            /// Checks one config file at a time (same-layer
            /// conflicts), with the value that file would give if it were the
            /// only one (over builtin Zig defaults), and its source: defaults
            /// when present, user, then each present overlay. Runs wherever the
            /// layers are merged (init, get, set, check, reload, watch), before
            /// `validate`; for `config set` it sees the candidate file. Every
            /// field of T needs a default unless each file sets it. Values are
            /// borrowed for the call only.
            validate_layer: ?*const fn (T, Source) ?Validation = null,
            pre_activate: ?PreActivate = null,
            secrets: ?SecretStore = null,
            events: ?*proto.events.Log = null,
            max_bytes: usize = 1024 * 1024,

            /// What config errors report for `source`: its tag name, or the
            /// overlay's name. For a failed `initReporting`, where there is no
            /// store to ask.
            pub fn sourceName(self: *const Options, source: Source) []const u8 {
                return switch (source) {
                    .builtin => "builtin",
                    .defaults => "defaults",
                    .user => "user",
                    _ => self.overlays[source.overlayIndex().?].name,
                };
            }

            /// The file of an overlay source; null for the other layers (the
            /// user file is `path`).
            pub fn sourcePath(self: *const Options, source: Source) ?[]const u8 {
                const i = source.overlayIndex() orelse return null;
                return self.overlays[i].path;
            }
        };

        gpa: Allocator,
        options: Options,
        path: []u8,
        active: Snapshot,
        failure: Failure = .{},
        /// Last effect failure, retained across set/check/validation failures for
        /// doctor. Cleared only after a successful activation attempt.
        activation_failure: ?ActivationFailure = null,
        observed: u64 = 0,
        next_watch_ms: i64 = 0,
        restart_required: bool = false,
        /// Index in `options.defaults` of the defaults file last read.
        defaults_used: ?usize = null,

        pub fn init(gpa: Allocator, options: Options) !Self {
            var failure: Failure = .{};
            return initReporting(gpa, options, &failure);
        }

        /// `init` that says why it failed: on error.InvalidConfig, `failure`
        /// holds the code, key and failing file (name it with
        /// `Options.sourceName` and `sourcePath`). It is left alone on any
        /// other error. A validator's failure on the merged config, which names
        /// no file by itself, is attributed to the narrowest file that sets the
        /// failing key; it has no source when no file does.
        pub fn initReporting(gpa: Allocator, options: Options, failure: *Failure) !Self {
            if (!std.fs.path.isAbsolute(options.path) or options.max_bytes == 0)
                return error.InvalidConfigPath;
            for (options.defaults) |d|
                if (!std.fs.path.isAbsolute(d)) return error.InvalidConfigPath;
            if (options.overlays.len > max_overlays) return error.InvalidConfigPath;
            for (options.overlays, 0..) |o, i| {
                if (!std.fs.path.isAbsolute(o.path) or !validOverlayName(o.name))
                    return error.InvalidConfigPath;
                for (options.overlays[0..i]) |q|
                    if (std.mem.eql(u8, o.name, q.name)) return error.InvalidConfigPath;
            }
            if (!validTarget(options.write, options.overlays.len)) return error.InvalidConfigPath;
            var self: Self = .{
                .gpa = gpa,
                .options = options,
                .path = try gpa.dupe(u8, options.path),
                .active = undefined,
            };
            errdefer gpa.free(self.path);
            const overlays = try gpa.alloc(Overlay, options.overlays.len);
            var copied_overlays: usize = 0;
            errdefer {
                for (overlays[0..copied_overlays]) |o| {
                    gpa.free(o.name);
                    gpa.free(o.path);
                }
                gpa.free(overlays);
            }
            for (options.overlays, overlays) |o, *out| {
                const name = try gpa.dupe(u8, o.name);
                errdefer gpa.free(name);
                out.* = .{ .name = name, .path = try gpa.dupe(u8, o.path) };
                copied_overlays += 1;
            }
            self.options.overlays = overlays;
            const defaults = try gpa.alloc([]const u8, options.defaults.len);
            var copied: usize = 0;
            errdefer {
                for (defaults[0..copied]) |d| gpa.free(d);
                gpa.free(defaults);
            }
            for (options.defaults, defaults) |d, *out| {
                out.* = try gpa.dupe(u8, d);
                copied += 1;
            }
            self.options.defaults = defaults;
            self.active = self.loadAttributed() catch |err| {
                if (err == error.InvalidConfig) failure.* = self.failure;
                return err;
            };
            self.observed = self.active.hash;
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.active.deinit();
            self.gpa.free(self.path);
            for (self.options.defaults) |d| self.gpa.free(d);
            self.gpa.free(self.options.defaults);
            for (self.options.overlays) |o| {
                self.gpa.free(o.name);
                self.gpa.free(o.path);
            }
            self.gpa.free(self.options.overlays);
            self.* = undefined;
        }

        fn validTarget(target: Source, overlays: usize) bool {
            if (target == .user) return true;
            const i = target.overlayIndex() orelse return false;
            return i < overlays;
        }

        /// What `config get` and config errors report for `source`: its tag
        /// name, or the overlay's name.
        pub fn sourceName(self: *const Self, source: Source) []const u8 {
            return self.options.sourceName(source);
        }

        /// The file of an overlay source; null for the other layers.
        pub fn sourcePath(self: *const Self, source: Source) ?[]const u8 {
            return self.options.sourcePath(source);
        }

        /// Borrowed until a successful reload, watch or deinit.
        pub fn current(self: *const Self) T {
            return self.active.value;
        }

        /// The file of a file layer, for error data: the user file, the
        /// defaults file in use, or the overlay's. Null for builtin values.
        pub fn filePath(self: *const Self, source: Source) ?[]const u8 {
            return switch (source) {
                .builtin => null,
                .defaults => if (self.defaults_used) |i| self.options.defaults[i] else null,
                .user => self.path,
                _ => self.sourcePath(source),
            };
        }

        fn fail(self: *Self, code: []const u8, key: []const u8) error{InvalidConfig} {
            return self.failure.set(code, key, null, null, null);
        }

        /// Malformed JSON at `key`, as the JSON reader described it.
        fn failJson(self: *Self, key: []const u8, d: json.Diagnostic) error{InvalidConfig} {
            return self.failure.set("invalid_params.config_json", key, null, null, d);
        }

        /// Gives a failure that names a file and a key, but no position, the
        /// position of that key in the file as it is on disk.
        fn locate(self: *Self) void {
            const source = self.failure.source orelse return;
            if (self.failure.line != 0 or self.failure.length == 0) return;
            const file = self.filePath(source) orelse return;
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const limit: std.Io.Limit = .limited(self.options.max_bytes);
            const io = self.options.io;
            const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, limit) catch return;
            const tree = json.parseTree(a, text, null) catch return;
            const offset = keys.keyOffset(tree, self.failure.key()) orelse return;
            const pos = json.position(text, offset);
            self.failure.line = pos.line;
            self.failure.column = pos.column;
        }

        /// File bytes of every layer; null when the file does not exist.
        const Raw = struct {
            defaults: ?[]const u8,
            user: []const u8,
            overlays: []const ?[]const u8,

            fn hash(raw: Raw) u64 {
                var h: std.hash.Wyhash = .init(0);
                hashFile(&h, raw.defaults);
                hashFile(&h, raw.user);
                for (raw.overlays) |o| hashFile(&h, o);
                return h.final();
            }

            fn hashFile(h: *std.hash.Wyhash, bytes: ?[]const u8) void {
                if (bytes) |d| {
                    h.update(std.mem.asBytes(&d.len));
                    h.update(d);
                } else h.update("-");
            }
        };

        fn readFile(self: *Self, a: Allocator, path: []const u8, source: Source) !?[]const u8 {
            const limit: std.Io.Limit = .limited(self.options.max_bytes);
            const io = self.options.io;
            const failed = "failed.config_io";
            return std.Io.Dir.cwd().readFileAlloc(io, path, a, limit) catch |err| switch (err) {
                error.FileNotFound => null,
                error.NotDir => if (source == .user)
                    self.failure.set(failed, "", source, null, null)
                else
                    null,
                error.OutOfMemory => return err,
                else => return self.failure.set(failed, "", source, null, null),
            };
        }

        fn read(self: *Self, a: Allocator) !Raw {
            const user = try self.readFile(a, self.path, .user) orelse "{}";
            const overlays = try a.alloc(?[]const u8, self.options.overlays.len);
            for (self.options.overlays, overlays, 0..) |o, *out, i|
                out.* = try self.readFile(a, o.path, .overlay(i));
            for (self.options.defaults, 0..) |p, i| {
                self.defaults_used = i;
                const bytes = try self.readFile(a, p, .defaults) orelse continue;
                return .{ .defaults = bytes, .user = user, .overlays = overlays };
            }
            self.defaults_used = null;
            return .{ .defaults = null, .user = user, .overlays = overlays };
        }

        /// The merged text of the layers as `T`. Only a key that no layer
        /// sets and that has no Zig default fails here.
        fn parseMerged(self: *Self, a: Allocator, text: []const u8) !T {
            var d: json.Diagnostic = .{};
            return json.parse(T, a, text, &d) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidJson => return self.failJson(d.key, d),
            };
        }

        /// Text the store wrote itself, as a `V`.
        fn parseOwn(self: *Self, comptime V: type, a: Allocator, text: []const u8) !V {
            var d: json.Diagnostic = .{};
            const tree = json.parseTree(a, text, &d) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidJson => return self.failJson("", d),
            };
            return json.mapNode(V, a, text, tree, tree.offset, "", &d) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidJson => return self.failJson(d.key, d),
            };
        }

        fn load(self: *Self) !Snapshot {
            var snap = try self.loadParsed();
            errdefer snap.deinit();
            try self.validate(snap.value);
            return snap;
        }

        fn loadAttributed(self: *Self) !Snapshot {
            var snap = try self.loadParsed();
            errdefer snap.deinit();
            self.validate(snap.value) catch |err| {
                if (err == error.InvalidConfig and self.failure.source == null)
                    self.failure.source = L.narrowestFile(snap.sources, self.failure.key());
                if (err == error.InvalidConfig) self.locate();
                return err;
            };
            return snap;
        }

        fn loadParsed(self: *Self) !Snapshot {
            var snap: Snapshot = .{ .arena = .init(self.gpa), .value = undefined };
            errdefer snap.deinit();
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            const raw = try self.read(scratch.allocator());
            snap.hash = raw.hash();
            try self.compose(&snap, scratch.allocator(), raw);
            return snap;
        }

        /// Effective value: builtin Zig defaults < defaults.json < config.json
        /// < overlays in order.
        fn compose(self: *Self, snap: *Snapshot, s: Allocator, raw: Raw) !void {
            var layers: [L.max_layers]Layer = undefined;
            var refs: [L.max_layers]Ref = undefined;
            var n: usize = 0;
            if (raw.defaults) |d| {
                layers[n] = try L.parseLayer(&self.failure, s, .file, .defaults, d);
                n += 1;
            }
            layers[n] = try L.parseLayer(&self.failure, s, .file, .user, raw.user);
            n += 1;
            for (raw.overlays, 0..) |o, i| if (o) |bytes| {
                layers[n] = try L.parseLayer(&self.failure, s, .file, .overlay(i), bytes);
                n += 1;
            };
            for (refs[0..n], layers[0..n]) |*r, *l| r.* = l.ref();
            var sources: std.ArrayList(SourceEntry) = .empty;
            const text = try L.mergeText(&self.failure, s, refs[0..n], null, &sources, .internal);
            const a = snap.arena.allocator();
            snap.value = try self.parseMerged(a, text);
            if (self.options.validate_layer) |check_layer| for (layers[0..n], refs[0..n]) |*l, r| {
                const own = try L.mergeText(&self.failure, s, &.{r}, null, null, .internal);
                const value = self.parseMerged(s, own) catch |err| {
                    if (err != error.InvalidConfig) return err;
                    // The same failure, on this layer, without the key.
                    self.failure.source = l.layer;
                    self.failure.length = 0;
                    return err;
                };
                if (check_layer(value, l.layer)) |v| return self.failValidation(v, l.layer);
            };
            for (sources.items) |*e| e.key = try a.dupe(u8, e.key);
            snap.sources = try a.dupe(SourceEntry, sources.items);
        }

        fn validate(self: *Self, value: T) !void {
            if (!reflect.validData(T, value)) return self.fail("invalid_params.config_value", "");
            inline for (policies) |policy| if (comptime policy.secret) {
                const ref = reflect.fieldAt(T, value, policy.key);
                if (ref.len != 0 and !validReference(ref))
                    return self.fail("invalid_params.config_secret", policy.key);
            };
            if (self.options.validate) |f| if (f(value)) |v| return self.failValidation(v, null);
        }

        fn failValidation(self: *Self, v: Validation, layer: ?Source) error{InvalidConfig} {
            const code = if (std.mem.startsWith(u8, v.code, "invalid_params.") and
                proto.errors.knownCode(v.code)) v.code else "invalid_params.config_value";
            // An overlay index the store does not have is dropped, not reported.
            var source = v.source orelse layer;
            if (source) |src| if (src.overlayIndex()) |i| if (i >= self.options.overlays.len) {
                source = null;
            };
            const err = self.failure.set(code, v.key, source, null, null);
            if (v.why) |text| self.failure.setWhyText(text);
            return err;
        }

        pub fn check(self: *Self) !void {
            var snap = try self.load();
            defer snap.deinit();
        }

        pub fn get(self: *Self, a: Allocator, key: []const u8) ![]const u8 {
            return (try self.lookup(a, key)).content;
        }

        /// Effective redacted value of `key` and where each value comes from.
        pub fn lookup(self: *Self, a: Allocator, key: []const u8) !Lookup {
            var snap = try self.load();
            defer snap.deinit();
            const canon = try self.canonical(a, snap.value, key);
            const content = self.render(a, snap.value, canon, true) catch |err| switch (err) {
                error.InvalidConfig => return self.fail("invalid_params.config_key", key),
                else => return err,
            };
            return L.lookup(a, snap.sources, canon, content);
        }

        /// Resolves a user key to its canonical form, where every map entry
        /// name is quoted (`floats.presets."venom.settings".width`). An
        /// unquoted entry name is the longest name present in `value` that
        /// the key continues with a valid field path; otherwise the whole
        /// remainder is a (new) entry name.
        fn canonical(self: *Self, a: Allocator, value: ?T, key: []const u8) ![]const u8 {
            if (comptime !hasMap(T)) {
                if (!keys.validKey(T, key)) return self.fail("invalid_params.config_key", key);
                return key;
            }
            var out: std.Io.Writer.Allocating = .init(a);
            const ok = keys.resolveKey(T, value, key, &out.writer) catch return error.OutOfMemory;
            if (!ok) return self.fail("invalid_params.config_key", key);
            return out.written();
        }

        fn render(self: *Self, a: Allocator, value: T, key: []const u8, redact: bool) ![]const u8 {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            const mode: L.WriteMode = if (redact) .redacted else .internal;
            var jw = L.stringifier(&out.writer, mode);
            const found = L.renderAt(T, value, key, "", mode, &jw) catch |err| return switch (err) {
                error.WriteFailed => error.OutOfMemory,
                else => err,
            };
            if (!found) return self.fail("invalid_params.config_key", key);
            return out.toOwnedSlice();
        }

        fn pending(self: *Self, a: Allocator, persisted: T) !bool {
            inline for (policies) |p| if (comptime p.restart) {
                const desired = try self.render(a, persisted, p.key, false);
                const active = try self.render(a, self.active.value, p.key, false);
                if (!std.mem.eql(u8, desired, active)) return true;
            };
            return false;
        }

        /// `setIn` the file `Options.write` names (the user file by default).
        pub fn set(self: *Self, key: []const u8, bytes: []const u8) !Change {
            return self.setIn(self.options.write, key, bytes);
        }

        /// Writes only the `target` file (`.user` or `Source.overlay(i)`):
        /// its own keys plus `key`. The value at `key`, one JSON value (for a
        /// string or enum key, text without a leading quote is the string
        /// itself), replaces that file's previous one; the effective config
        /// (every layer) must validate. The file is rewritten whole,
        /// canonically: two-space indent, struct fields in declaration order,
        /// map and list entries in their order, its `$schema` kept. A missing
        /// overlay file is created.
        pub fn setIn(self: *Self, target: Source, key: []const u8, bytes: []const u8) !Change {
            try self.checkKey(target, key);
            if (bytes.len > self.options.max_bytes)
                return self.fail("invalid_params.config_value", key);
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const canon = try self.canonicalIn(a, key);

            var text = bytes;
            var node: json.Node = undefined;
            const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
            if ((trimmed.len == 0 or trimmed[0] != '"') and keys.textKey(T, canon, trimmed)) {
                text = trimmed;
                node = .{ .offset = 0, .data = .{ .string = trimmed } };
            } else {
                var d: json.Diagnostic = .{};
                node = json.parseTree(a, bytes, &d) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.InvalidJson => return self.failJson(key, d),
                };
            }
            inline for (policies) |p| if (comptime p.secret) {
                if (std.mem.eql(u8, canon, p.key)) node = try self.storeSecret(a, key, text, node);
            };
            // The value nested under the key: the top layer above the file.
            const segments = try keys.split(a, canon);
            var depth = segments.len;
            while (depth > 0) {
                depth -= 1;
                const one = try a.alloc(json.Field, 1);
                one[0] = .{ .key = segments[depth], .offset = 0, .value = node };
                node = .{ .offset = 0, .data = .{ .object = one } };
            }
            const patch: Layer = .{ .tag = .input, .layer = target, .text = text, .root = node };

            const raw = try self.read(a);
            const own = try self.ownLayer(a, raw, target);
            const before = try L.mergeText(&self.failure, a, &.{own.ref()}, null, null, .file);
            const both = [_]Ref{ own.ref(), patch.ref() };
            const after = L.mergeText(&self.failure, a, &both, canon, null, .file) catch |err| {
                // Errors in the set value carry the key as given.
                if (err == error.InvalidConfig and
                    self.failure.source == null and
                    std.mem.eql(u8, self.failure.key(), canon))
                {
                    self.failure.setKey(key);
                    self.failure.line = 0;
                    self.failure.column = 0;
                }
                return err;
            };
            const output = try std.mem.concat(a, u8, &.{ after, "\n" });
            if (output.len > self.options.max_bytes)
                return self.fail("invalid_params.config_value", key);

            const next = try withFile(a, raw, target, output);
            const restart = try self.checkCandidate(a, next);
            if (std.mem.eql(u8, before, after))
                return .{ .changed = false, .restart_required = restart };
            try self.replaceFile(a, target, key, output, next, restart);
            return .{ .changed = true, .restart_required = restart };
        }

        /// `setIn` and `unsetIn`: the file and key they were given are valid.
        fn checkKey(self: *Self, target: Source, key: []const u8) !void {
            if (!validTarget(target, self.options.overlays.len)) return error.InvalidConfigPath;
            if (key.len == 0 or (comptime !hasMap(T)) and !keys.validKey(T, key))
                return self.fail("invalid_params.config_key", key);
        }

        /// `canonical` for a write: unquoted map entry names resolve against
        /// the effective config; when it cannot load, only quoted names address
        /// existing entries.
        fn canonicalIn(self: *Self, a: Allocator, key: []const u8) ![]const u8 {
            var known: ?Snapshot = null;
            defer if (known) |*k| k.deinit();
            if (comptime hasMap(T)) known = self.loadParsed() catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
            return self.canonical(a, if (known) |k| k.value else null, key);
        }

        /// The value `config set` gives secret `key`: plaintext goes to the
        /// secret store and its reference replaces it; an empty value or a
        /// reference stays.
        fn storeSecret(
            self: *Self,
            a: Allocator,
            key: []const u8,
            text: []const u8,
            node: json.Node,
        ) !json.Node {
            const failed = "failed.config_secret_store";
            var d: json.Diagnostic = .{};
            const mapped = json.mapNode([]const u8, a, text, node, 0, "", &d);
            const raw = mapped catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidJson => return self.failJson(key, d),
            };
            if (raw.len == 0 or validReference(raw)) return node;
            const store = self.options.secrets orelse return self.fail(failed, key);
            const ref = store.vtable.put(store.ptr, a, key, raw) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return self.fail(failed, key),
            };
            if (!validReference(ref)) return self.fail(failed, key);
            return .{ .offset = 0, .data = .{ .string = ref } };
        }

        /// The `target` file of `raw` as a layer; a missing overlay is empty.
        fn ownLayer(self: *Self, a: Allocator, raw: Raw, target: Source) !Layer {
            const bytes = if (target.overlayIndex()) |i| raw.overlays[i] orelse "{}" else raw.user;
            return L.parseLayer(&self.failure, a, .file, target, bytes);
        }

        /// `raw` with the `target` file holding `output`.
        fn withFile(a: Allocator, raw: Raw, target: Source, output: []const u8) !Raw {
            var next = raw;
            if (target.overlayIndex()) |i| {
                const overlays = try a.dupe(?[]const u8, raw.overlays);
                overlays[i] = output;
                next.overlays = overlays;
            } else next.user = output;
            return next;
        }

        /// Checks the effective config of the layers in `next`, and says
        /// whether it needs a restart.
        fn checkCandidate(self: *Self, a: Allocator, next: Raw) !bool {
            var snap: Snapshot = .{ .arena = .init(self.gpa), .value = undefined };
            defer snap.deinit();
            try self.compose(&snap, a, next);
            try self.validate(snap.value);
            return self.pending(a, snap.value);
        }

        /// Atomically replaces the `target` file with `output`; `next` is every
        /// layer's bytes after the write.
        fn replaceFile(
            self: *Self,
            a: Allocator,
            target: Source,
            key: []const u8,
            output: []const u8,
            next: Raw,
            restart: bool,
        ) !void {
            const io = self.options.io;
            const failed = "failed.config_io";
            // Replace the real file (a symlink stays one), in its own directory,
            // with its mode; a new file is private.
            const path = self.filePath(target).?;
            const dest = paths.followLinks(a, io, path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return self.fail(failed, key),
            };
            const stat = std.Io.Dir.cwd().statFile(io, dest, .{});
            const existing: ?std.Io.File.Permissions = if (stat) |st|
                st.permissions
            else |err| switch (err) {
                error.FileNotFound => null,
                else => return self.fail(failed, key),
            };
            // A read-only file was made so on purpose; replacing it would work.
            if (existing) |mode| if (mode.toMode() & 0o222 == 0) return self.fail(failed, key);

            var file = std.Io.Dir.cwd().createFileAtomic(io, dest, .{
                .make_path = true,
                .replace = true,
                .permissions = existing orelse .fromMode(0o600),
            }) catch return self.fail(failed, key);
            defer file.deinit(io);
            // The umask must not narrow an existing file's mode.
            if (existing) |mode|
                file.file.setPermissions(io, mode) catch return self.fail(failed, key);
            var buffer: [4096]u8 = undefined;
            var writer = file.file.writer(io, &buffer);
            writer.interface.writeAll(output) catch return self.fail(failed, key);
            writer.interface.flush() catch return self.fail(failed, key);
            file.file.sync(io) catch return self.fail(failed, key);

            const event = if (self.options.events) |log|
                try log.prepare("config:root", "config.changed", .{ .restart_required = restart })
            else
                null;
            var committed = false;
            defer if (!committed) {
                if (event) |e| e.abort();
            };
            file.replace(io) catch return self.fail(failed, key);
            if (event) |e| e.commit();
            committed = true;
            // Own writes are not external watcher changes: set never reloads.
            self.observed = next.hash();
            self.restart_required = restart;
        }

        /// `unsetIn` the file `Options.write` names (the user file by default).
        pub fn unset(self: *Self, key: []const u8) !Unset {
            return self.unsetIn(self.options.write, key);
        }

        /// Removes `key` from the `target` file (`.user` or
        /// `Source.overlay(i)`), so the effective value falls back to the
        /// layers below. An object left empty by the removal is removed too
        /// (the file's root stays). The effective config must validate; the
        /// file is rewritten whole and canonically, like `setIn`. A key the
        /// file does not hold is no error: `removed` is false and nothing is
        /// written.
        pub fn unsetIn(self: *Self, target: Source, key: []const u8) !Unset {
            try self.checkKey(target, key);
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const canon = try self.canonicalIn(a, key);
            const segments = try keys.split(a, canon);

            const raw = try self.read(a);
            const own = try self.ownLayer(a, raw, target);
            const pruned = try keys.withoutKey(a, own.root, segments);
            var next = raw;
            var output: []const u8 = "";
            var changed = false;
            if (pruned) |tree| {
                var rest = own;
                rest.root = tree;
                const before = try L.mergeText(&self.failure, a, &.{own.ref()}, null, null, .file);
                const after = try L.mergeText(&self.failure, a, &.{rest.ref()}, null, null, .file);
                changed = !std.mem.eql(u8, before, after);
                output = try std.mem.concat(a, u8, &.{ after, "\n" });
                next = try withFile(a, raw, target, output);
            }

            const restart = try self.checkCandidate(a, next);
            if (changed) try self.replaceFile(a, target, key, output, next, restart);
            return .{ .removed = pruned != null, .changed = changed, .restart_required = restart };
        }

        pub fn reload(self: *Self) !Change {
            var next = try self.load();
            var transferred = false;
            defer if (!transferred) next.deinit();
            const a = next.arena.allocator();
            const restart = try self.pending(a, next.value);
            inline for (policies) |p| if (comptime p.restart) {
                const old = try self.render(a, self.active.value, p.key, false);
                const field = reflect.fieldPtr(T, &next.value, p.key);
                field.* = try self.parseOwn(reflect.keyType(T, p.key), a, old);
            };
            // Cross-field validators also apply to the effective hot/restart mix.
            try self.validate(next.value);
            const before = try self.render(a, self.active.value, "", false);
            const after = try self.render(a, next.value, "", false);
            const changed = !std.mem.eql(u8, before, after);
            const activate = changed or restart != self.restart_required;
            const log = if (activate) self.options.events else null;
            const event = if (log) |l|
                try l.prepare("config:root", "config.reloaded", .{ .restart_required = restart })
            else
                null;
            var committed = false;
            defer if (!committed) {
                if (event) |e| e.abort();
            };
            // All shared fallible work is complete before product cleanup.
            if (self.options.pre_activate) |hook| {
                if (hook.vtable.apply(hook.ptr, self.active.value, next.value)) |failure| {
                    self.activation_failure = failure;
                    return self.fail("failed.config_activation", "");
                }
            }
            self.activation_failure = null;
            if (activate) {
                self.active.deinit();
                self.active = next;
                transferred = true;
                if (event) |e| e.commit();
            }
            committed = true;
            self.restart_required = restart;
            self.observed = next.hash;
            return .{ .changed = changed, .restart_required = restart };
        }

        /// Polling watcher, at most twice per second. Invalid external edits
        /// return an error once per content hash; the active snapshot survives.
        pub fn watch(self: *Self, now_ms: i64) !void {
            if (now_ms < self.next_watch_ms) return;
            self.next_watch_ms = now_ms +| 500;
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const hash = (try self.read(arena.allocator())).hash();
            if (hash == self.observed) return;
            self.observed = hash;
            _ = try self.reload();
        }

        /// JSON Schema of the config file. A struct type that holds itself
        /// (a split tree) is described once, under `$defs`, and referenced.
        pub fn schema(self: *Self, a: Allocator) ![]const u8 {
            _ = self;
            return json_schema.write(T, policies, a);
        }

        /// Compose this entity with the product's other snapshot providers.
        pub fn capture(self: *Self, a: Allocator) anyerror![]const proto.events.Entity {
            const result = try a.alloc(proto.events.Entity, 1);
            var snap = try self.load();
            defer snap.deinit();
            result[0] = .{
                .resource = "config:root",
                .entity_type = "config",
                .event_types = &.{ "config.changed", "config.reloaded" },
                .content = try std.json.Stringify.valueAlloc(
                    a,
                    .{
                        .content = try self.render(a, snap.value, "", true),
                        .active_content = try self.render(a, self.active.value, "", true),
                        .restart_required = try self.pending(a, snap.value),
                    },
                    .{},
                ),
            };
            return result;
        }

        pub fn bindings(self: *Self) [verbs.len]proto.Binding {
            var result: [verbs.len]proto.Binding = undefined;
            for (verbs, &result) |v, *binding| binding.* = .{
                .verb = v.name,
                .handler = proto.VerbHandler.init(self),
            };
            return result;
        }

        pub fn call(self: *Self, c: *proto.Call) anyerror!void {
            const verb: config_verbs.Verb = .of(c.verb.name);
            if (!try c.authorize(verb.right(), .{ .kind = "config", .id = "root" })) return;
            config_verbs.run(self, verb, c) catch |err| switch (err) {
                error.InvalidConfig => {
                    // A `config set` or `unset` candidate is not on disk: no position from there.
                    if (!verb.writes()) self.locate();
                    return config_verbs.fail(self, verb, c);
                },
                else => return err,
            };
        }
    };
}

const validReference = reference.valid;

test {
    _ = @import("json.zig");
    _ = @import("key.zig");
    _ = @import("layers.zig");
    _ = @import("paths.zig");
    _ = @import("reflect.zig");
    _ = @import("schema.zig");
    _ = @import("verbs.zig");
    _ = reference;
    _ = @import("tests.zig");
    _ = @import("json_tests.zig");
}
