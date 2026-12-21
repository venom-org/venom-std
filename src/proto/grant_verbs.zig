//! Shared grant verb schema bundle. merge() is also used by the CLI generator;
//! Dispatcher binds these handlers itself. Product handlers cannot override it.

const std = @import("std");
const s = @import("schema.zig");
const g = @import("grants.zig");
const iface = @import("iface");
const audit = @import("audit.zig");
const dispatch = @import("dispatch.zig");
const proc = @import("sys").process;
const os = @import("os.zig");
const json = @import("json.zig");

const nullable_string: s.Type = .{ .kind = .string, .nullable = true };

const grant: s.Type = .{ .kind = .object, .fields = &.{
    .{
        .name = "right",
        .summary = "Capability",
        .type = .{
            .kind = .string,
            .choices = &.{ "none", "read", "write", "respond", "files", "spawn", "admin" },
        },
        .required = true,
    },
    .{ .name = "scope", .summary = "Resource selector", .type = s.string, .required = true },
} };

// Grant records carry an explicit null for an absent parent and expiry.
const principal: s.Type = .{ .kind = .object, .fields = &.{
    .{ .name = "principal", .summary = "Principal ID", .type = s.string, .required = true },
    .{ .name = "kind", .summary = "Principal kind", .type = s.string, .required = true },
    .{ .name = "parent", .summary = "Issuing principal", .type = nullable_string },
    .{ .name = "grants", .summary = "Issued grants", .type = s.array(grant), .required = true },
    .{ .name = "expires", .summary = "Expiry in RFC 3339 UTC", .type = nullable_string },
    .{ .name = "pane", .summary = "Bound pane", .type = s.string },
    .{ .name = "label", .summary = "Human label", .type = s.string },
    .{
        .name = "namespace",
        .summary = "Tool namespace; user when none was issued",
        .type = s.string,
        .required = true,
    },
    .{ .name = "capped_by", .summary = "Additional floor cap", .type = s.array(s.string) },
    .{
        .name = "restored",
        .summary = "Read back from the bound file at this daemon's start, not issued by it",
        .type = s.boolean,
    },
} };

const peer: s.Type = .{
    .kind = .object,
    .fields = &.{
        .{ .name = "pid", .summary = "Peer PID", .type = s.integer, .required = true },
        .{ .name = "exe", .summary = "Peer executable", .type = s.string },
        .{
            .name = "start",
            .summary = "Process start time, on a restored record: this names the bound process, " ++
                "not a peer",
            .type = s.integer,
        },
    },
};

const record: s.Type = .{ .kind = .object, .fields = &.{
    .{ .name = "ts", .summary = "UTC timestamp", .type = s.string, .required = true },
    .{ .name = "source", .summary = "Daemon instance", .type = s.string, .required = true },
    .{ .name = "event", .summary = "Audit event", .type = s.string, .required = true },
    .{ .name = "principal", .summary = "Principal", .type = s.string, .required = true },
    .{ .name = "peer", .summary = "OS attribution", .type = peer, .required = true },
    .{ .name = "verb", .summary = "Verb", .type = s.string, .required = true },
    .{ .name = "right", .summary = "Required grant", .type = s.string, .required = true },
    .{ .name = "resource", .summary = "Named resource", .type = s.string },
    .{ .name = "code", .summary = "Denial code", .type = s.string },
    .{ .name = "target", .summary = "Target principal", .type = s.string },
    .{ .name = "cascade", .summary = "Descendant count", .type = s.integer },
} };

pub const verbs = [_]s.Verb{
    .{
        .name = "whoami",
        .summary = "Show the caller and its issued grants (what an unknown caller may do " ++
            "depends on the server's grant policy; denied.* exits 4)",
        .grant = .none,
        .result = principal,
    },
    .{
        .name = "grant.list",
        .summary = "List visible principals",
        .grant = .read,
        .params = &.{.{ .name = "principal", .summary = "Principal to list", .type = s.string }},
        .result = .{
            .kind = .object,
            .fields = &.{
                .{
                    .name = "principals",
                    .summary = "Visible principal records",
                    .type = s.array(principal),
                    .required = true,
                },
            },
        },
    },
    .{
        .name = "grant.issue",
        .summary = "Issue an attenuated token, returned once; with pid, bind a principal to " ++
            "that process instead, with no token",
        .grant = .spawn,
        .params = &.{
            .{
                .name = "grants",
                .summary = "Requested grants",
                .type = s.array(grant),
                .required = true,
            },
            .{
                .name = "ttl",
                .summary = "Lifetime in seconds",
                .type = .{ .kind = .integer, .min = 1, .max = 4294967295 },
            },
            .{ .name = "label", .summary = "Human label", .type = s.string },
            .{
                .name = "namespace",
                .summary = "Tool namespace ([a-z][a-z0-9-]{0,31}); defaults to the issuer's. " ++
                    "Owner and admin may pass any but the daemon's tool name (venomx), others " ++
                    "only their own",
                .type = s.string,
            },
            .{
                .name = "pid",
                .summary = "Bind to this process alone, not those below it: no token, no expiry " ++
                    "unless ttl is given, and kept across a restart of this daemon while the " ++
                    "process lives. Only the owner, an admin or a process principal may",
                .type = .{ .kind = .integer, .min = 2, .max = 2147483647 },
            },
        },
        .result = .{ .kind = .object, .fields = &.{
            .{ .name = "principal", .summary = "New ID", .type = s.string, .required = true },
            .{
                .name = "token",
                .summary = "Secret token, returned once; none with pid",
                .type = s.string,
            },
            .{
                .name = "expires",
                .summary = "Expiry; null for a bound principal with no ttl",
                .type = nullable_string,
                .required = true,
            },
        } },
    },
    .{
        .name = "grant.revoke",
        .summary = "Revoke a principal and its descendants",
        .grant = .spawn,
        .params = &.{
            .{
                .name = "principal",
                .summary = "Principal to revoke",
                .type = s.string,
                .required = true,
            },
        },
        .result = .{
            .kind = .object,
            .fields = &.{
                .{
                    .name = "revoked",
                    .summary = "Revoked IDs",
                    .type = s.array(s.string),
                    .required = true,
                },
            },
        },
    },
    .{
        .name = "audit",
        .summary = "Read recent audit records",
        .grant = .admin,
        .params = &.{
            .{
                .name = "limit",
                .summary = "Maximum records",
                .type = .{ .kind = .integer, .min = 1, .max = 1000 },
                .default = "100",
            },
        },
        .result = .{
            .kind = .object,
            .fields = &.{
                .{
                    .name = "records",
                    .summary = "Audit records, newest last",
                    .type = s.array(record),
                    .required = true,
                },
            },
        },
    },
};

pub fn find(name: []const u8) ?*const s.Verb {
    for (&verbs) |*v| if (std.mem.eql(u8, name, v.name)) return v;
    return null;
}

/// Adds the shared grant verbs to a schema.
pub fn merge(comptime model: s.Schema) s.Schema {
    return mergeWith(model, &.{});
}

/// `merge`, with `members` of the product's own in the result of `whoami`,
/// after the shared ones. `DispatcherOptions.whoami` fills them. One that not
/// every caller has is not `required`.
pub fn mergeWith(comptime model: s.Schema, comptime members: []const s.Field) s.Schema {
    for (model.verbs) |v| if (find(v.name) != null) @compileError(
        "product cannot override shared grant verbs",
    );
    for (members) |m| for (principal.fields.?) |f| if (std.mem.eql(u8, m.name, f.name))
        @compileError("product cannot override the whoami member '" ++ m.name ++ "'");
    var shared = verbs;
    for (&shared) |*v| if (std.mem.eql(u8, v.name, "whoami")) {
        v.result.fields = principal.fields.? ++ members;
    };
    const all = model.verbs[0..model.verbs.len].* ++ shared;
    var out = model;
    out.verbs = &all;
    return out;
}

/// Fills the members that a product adds to the result of `whoami`. Only that
/// verb has them: the principal in `hello` and those of `grant.list` do not.
/// It runs synchronously: keep it cheap and do not block. An error ends the
/// call with `internal`.
pub const Whoami = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        whoami: *const fn (*anyopaque, who: g.Identity, to: *Members) anyerror!void,
    };

    /// The result on its way to the caller.
    pub const Members = struct {
        /// Lives until the call is answered.
        arena: std.mem.Allocator,
        object: *std.json.ObjectMap,

        /// `value` is anything JSON can encode; null optional fields are left
        /// out. A shared member cannot be replaced.
        pub fn put(self: *Members, name: []const u8, value: anytype) !void {
            if (self.object.contains(name)) return error.MemberExists;
            const parsed = try std.json.parseFromSliceLeaky(
                std.json.Value,
                self.arena,
                try json.omitNull(self.arena, value),
                .{},
            );
            try self.object.put(self.arena, try self.arena.dupe(u8, name), parsed);
        }
    };

    pub fn init(impl: anytype) Whoami {
        const T = @typeInfo(@TypeOf(impl)).pointer.child;
        iface.assertImplements(VTable, T);
        return .{ .ptr = impl, .vtable = &struct {
            const vt: VTable = .{ .whoami = whoami };

            fn whoami(ptr: *anyopaque, who: g.Identity, to: *Members) anyerror!void {
                return iface.cast(T, ptr).whoami(who, to);
            }
        }.vt };
    }
};

pub fn principalValue(
    a: std.mem.Allocator,
    reg: *const g.Registry,
    identity: g.Identity,
    id: g.Id,
) !std.json.Value {
    const p = reg.get(id).?;
    var idbuf: [24]u8 = undefined;
    var parentbuf: [24]u8 = undefined;
    var tsbuf: [32]u8 = undefined;
    var floorbuf: [24]u8 = undefined;
    const floor: ?[]const u8 = switch (identity.floor) {
        .outside => null,
        .orphan => "unknown",
        .bound => |f| if (f != id and !reg.descendant(id, f)) g.name(f, &floorbuf) else null,
    };

    const caps: ?[1][]const u8 = if (floor) |f| .{f} else null;
    const bytes = try json.omitNull(
        a,
        .{
            .principal = g.name(id, &idbuf),
            .kind = @tagName(p.kind),
            .parent = if (p.parent) |n| g.name(n, &parentbuf) else null,
            .grants = p.grants,
            .expires = if (p.expires) |e| try audit.timestamp(e, &tsbuf) else null,
            .pane = p.pane,
            .label = if (p.label.len > 0) p.label else null,
            .namespace = reg.namespaceOf(id),
            .capped_by = caps,
            .restored = if (p.restored) true else null,
        },
    );

    var value = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        bytes,
        .{ .allocate = .alloc_always },
    );

    if (p.parent == null) try value.object.put(a, "parent", .null);
    if (p.expires == null) try value.object.put(a, "expires", .null);
    return value;
}

/// The shared grant verbs, one handler each.
const Verb = enum { whoami, @"grant.list", @"grant.issue", @"grant.revoke", audit };

pub fn call(d: *dispatch.Dispatcher, c: *dispatch.Call) anyerror!void {
    const reg = c.conn.registry orelse return c.fail(
        "internal.registry",
        "no grant registry attached",
        null,
    );

    // The dispatcher calls this only for the verbs in `verbs`.
    return switch (std.meta.stringToEnum(Verb, c.verb.name).?) {
        .whoami => answerWhoami(d, c, reg),
        .@"grant.list" => list(c, reg),
        .@"grant.issue" => issue(c, reg),
        .@"grant.revoke" => revoke(c, reg),
        .audit => recent(c),
    };
}

fn answerWhoami(d: *dispatch.Dispatcher, c: *dispatch.Call, reg: *g.Registry) !void {
    const who = c.conn.identity;
    var value = try principalValue(c.arena(), reg, who, who.principal);
    if (d.options.whoami) |product| {
        var members: Whoami.Members = .{ .arena = c.arena(), .object = &value.object };
        try product.vtable.whoami(product.ptr, who, &members);
    }
    return c.ok(value);
}

fn issue(c: *dispatch.Call, reg: *g.Registry) !void {
    const now = g.nowSeconds();
    const a = c.arena();
    const values = c.list("grants");
    const gs = try a.alloc(g.Grant, values.len);
    for (values, gs) |v, *entry| entry.* = .{
        .right = std.meta.stringToEnum(g.Right, json.str(v, "right").?).?,
        .scope = json.str(v, "scope").?,
    };
    const ttl = c.int("ttl");
    const namespace = c.str("namespace");
    const pid = c.int("pid");

    // Checked before the process is looked at, so a caller that may not
    // bind learns nothing about which pids exist.
    if (pid != null and !reg.mayBind(c.conn.identity, now))
        return c.fail(
            "denied.bind",
            "only the owner, an admin or a process principal may bind a process",
            null,
        );
    const root: ?proc.Ref = if (pid) |v| blk: {
        const n: os.c.pid_t = @intCast(v);
        if (n == os.c.getpid())
            return c.fail("invalid_params.pid", "cannot bind the daemon itself", null);
        const st = proc.stat(n) catch return c.fail(
            "not_found.process",
            "no such process",
            .{ .pid = v },
        );
        break :blk st.ref;
    } else null;

    const issued = reg.issueChild(
        c.conn.identity,
        .{
            .kind = if (root != null) .process else .token,
            .root = root,
            .grants = gs,
            .ttl = if (ttl) |t| @intCast(t) else null,
            .label = c.str("label") orelse "",
            .namespace = namespace,
        },
        now,
    ) catch |err| return issueFailure(c, err, namespace, pid);
    defer {
        std.crypto.secureZero(u8, @constCast(issued.token));
        reg.gpa.free(issued.token);
    }

    var idbuf: [24]u8 = undefined;
    var tsbuf: [32]u8 = undefined;
    if (root != null) {
        // Grant records carry an explicit null for an absent expiry.
        var bound: std.json.ObjectMap = .empty;
        try bound.put(a, "principal", .{ .string = g.name(issued.principal, &idbuf) });
        try bound.put(
            a,
            "expires",
            if (issued.expires) |e| .{ .string = try audit.timestamp(e, &tsbuf) } else .null,
        );
        return c.ok(std.json.Value{ .object = bound });
    }
    return c.ok(
        .{
            .principal = g.name(issued.principal, &idbuf),
            .token = issued.token,
            .expires = try audit.timestamp(issued.expires.?, &tsbuf),
        },
    );
}

fn issueFailure(c: *dispatch.Call, err: anyerror, namespace: ?[]const u8, pid: ?i64) !void {
    return switch (err) {
        error.InvalidNamespace => c.fail(
            "invalid_params.namespace",
            "namespace must match [a-z][a-z0-9-]{0,31}",
            null,
        ),
        error.NamespaceDenied => c.fail(
            "denied.namespace",
            "caller may not issue this namespace",
            .{ .namespace = namespace.? },
        ),
        error.ProcessBound => c.fail(
            "conflict.process_bound",
            "a principal is already bound to this process",
            .{ .pid = pid.? },
        ),
        error.ProcessManager => c.fail(
            "conflict.process_manager",
            "this process starts processes for others, so it can't be bound",
            .{ .pid = pid.? },
        ),
        error.BindDenied => c.fail(
            "denied.bind",
            "only the owner, an admin or a process principal may bind a process",
            null,
        ),
        else => c.fail(switch (err) {
            error.InvalidScope => "invalid_params.grant_scope",
            error.InvalidLabel => "invalid_params.label",
            error.OutOfMemory => return err,
            else => "denied.delegation",
        }, "cannot issue requested grants", null),
    };
}

fn recent(c: *dispatch.Call) !void {
    const log = c.conn.audit orelse return c.fail(
        "unavailable.audit",
        "audit log unavailable",
        null,
    );
    return c.ok(.{ .records = try log.recent(c.arena(), @intCast(c.int("limit").?)) });
}

fn list(c: *dispatch.Call, reg: *g.Registry) !void {
    const now = g.nowSeconds();
    const a = c.arena();
    const p = try target(c, reg, now) orelse return;
    var principals: std.ArrayList(std.json.Value) = .empty;
    for (reg.entries.items) |entry| if (!entry.revoked and
        reg.descendant(entry.id, p.id) and
        reg.principalVisible(c.conn.identity, entry.id, now)) try principals.append(
        a,
        try principalValue(a, reg, .{}, entry.id),
    );
    return c.ok(.{ .principals = principals.items });
}

fn revoke(c: *dispatch.Call, reg: *g.Registry) !void {
    const now = g.nowSeconds();
    const a = c.arena();
    const p = try target(c, reg, now) orelse return;
    var revoked: std.ArrayList([]const u8) = .empty;
    for (reg.entries.items) |entry| if (!entry.revoked and reg.descendant(entry.id, p.id)) {
        var buf: [24]u8 = undefined;
        try revoked.append(a, try a.dupe(u8, g.name(entry.id, &buf)));
    };

    reg.revoke(c.conn.identity, p.id, now) catch return c.fail(
        "denied.spawn",
        "cannot revoke principal",
        null,
    );
    return c.ok(.{ .revoked = revoked.items });
}

/// The principal `grant.list` and `grant.revoke` act on: the `principal`
/// param, else the owner for an admin and the caller for anyone else. Null
/// when the call already failed.
fn target(c: *dispatch.Call, reg: *g.Registry, now: i64) !?*const g.Principal {
    const id = if (c.str("principal")) |t|
        g.parseId(t) orelse {
            try c.fail("invalid_params.principal", "invalid principal ID", null);
            return null;
        }
    else if (reg.allows(c.conn.identity, .admin, null, now))
        g.owner
    else
        c.conn.identity.principal;

    if (!reg.principalVisible(c.conn.identity, id, now)) {
        try c.fail("denied.read", "principal is outside caller scope", null);
        return null;
    }
    return reg.get(id) orelse {
        try c.fail("not_found.principal", "principal not found", null);
        return null;
    };
}
