//! `process` principals outlive a restart of their daemon.
//! They hold no credential, so the one who bound them need not be there to do it
//! again. The file sits next to the socket, mode 0600, and survives a clean stop.
//! An entry comes back only if its `(pid, starttime)` still lives, under a new
//! ID, and never with `admin`: a same-UID process can edit this file, which is
//! outside the sanctioned channel, and that bounds what it gets.
//! A marked process isn't refused here, unlike at `grant.issue`: an agent view
//! is bound before it marks itself to run its own shells, and has to come back.

const std = @import("std");
const grants = @import("grants.zig");
const os = @import("os.zig");
const sys = @import("sys");
const proc = sys.process;
const c = os.c;

/// A bigger file restores nothing.
const max_bytes = (1 << 20) - 1;

const Entry = struct {
    id: u64,
    parent: u64,
    pid: i32,
    start: u64,
    grants: []const grants.Grant,
    label: []const u8 = "",
    namespace: ?[]const u8 = null,
    expires: ?i64 = null,
};

fn holdsAdmin(gs: []const grants.Grant) bool {
    for (gs) |g| if (g.right == .admin) return true;
    return false;
}

/// Replaces the file with what is live now; no such principal, no file.
pub fn save(
    gpa: std.mem.Allocator,
    reg: *const grants.Registry,
    dir: c.fd_t,
    name: [:0]const u8,
    now: i64,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: std.ArrayList(Entry) = .empty;
    var kept: std.AutoHashMapUnmanaged(u64, void) = .empty;
    try kept.put(a, grants.owner, {});
    // Entries are in ID order, so a parent comes before its children.
    for (reg.entries.items) |p| {
        if (p.kind != .process or
            p.revoked or
            p.cap != null or
            !reg.live(p.id, now) or
            holdsAdmin(p.grants)) continue;
        const parent = p.parent orelse continue;
        if (!kept.contains(parent)) continue;
        const root = p.root orelse continue;
        try kept.put(a, p.id, {});
        try entries.append(
            a,
            .{
                .id = p.id,
                .parent = parent,
                .pid = root.pid,
                .start = root.start,
                .grants = p.grants,
                .label = p.label,
                .namespace = p.namespace,
                .expires = p.expires,
            },
        );
    }

    if (entries.items.len == 0) {
        if (c.unlinkat(dir, name, 0) != 0 and c.errno(-1) != .NOENT) return error.SystemResources;
        return;
    }

    const bytes = try std.json.Stringify.valueAlloc(a, entries.items, .{});
    try sys.fs.writeFileAtomicAt(dir, name, bytes, .{});
}

/// Restores what the file holds. A file that is missing, not plainly ours, or
/// unreadable restores nothing: the panes are then `unknown`, which says so.
pub fn load(
    gpa: std.mem.Allocator,
    reg: *grants.Registry,
    dir: c.fd_t,
    name: [:0]const u8,
    now: i64,
) !void {
    // Checked on the open descriptor: a FIFO or a symlink swapped in fails
    // the open instead of blocking or redirecting the daemon's start.
    const file = sys.fs.openFile(dir, name, .{}) catch return;
    defer file.close();
    const st = file.stat;
    if (st.uid != c.getuid() or
        st.mode & 0o077 != 0 or
        st.nlink != 1) return;

    const bytes = file.readAlloc(gpa, max_bytes) catch |err|
        return if (err == error.OutOfMemory) err else {};
    defer gpa.free(bytes);
    var parsed = std.json.parseFromSlice(
        []const Entry,
        gpa,
        bytes,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };

    defer parsed.deinit();
    var ids: std.AutoHashMapUnmanaged(u64, grants.Id) = .empty;
    defer ids.deinit(gpa);
    try ids.put(gpa, grants.owner, grants.owner);
    // The next save writes the new IDs, or removes the file.
    reg.bound_dirty = true;
    for (parsed.value) |e| {
        const parent = ids.get(e.parent) orelse continue;
        const root: proc.Ref = .{ .pid = e.pid, .start = e.start };
        if (e.pid <= 1 or e.pid == c.getpid() or !proc.alive(root) or reg.boundTo(root, now))
            continue;
        if (e.expires) |x| if (x <= now) continue;
        if (holdsAdmin(e.grants) or !validGrants(e.grants) or !validLabel(e.label)) continue;
        if (e.namespace) |ns| if (!grants.validNamespace(ns) or
            std.mem.eql(u8, ns, reg.ownerNamespace())) continue;
        try ids.put(
            gpa,
            e.id,
            try reg.restoreProcess(parent, root, e.grants, e.label, e.namespace, e.expires),
        );
    }
}

fn validGrants(gs: []const grants.Grant) bool {
    for (gs) |g| grants.validateGrant(g) catch return false;
    return true;
}

fn validLabel(label: []const u8) bool {
    if (label.len > 64) return false;
    for (label) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

extern "c" fn mkfifoat(dir: c.fd_t, path: [*:0]const u8, mode: c.mode_t) c_int;

test "load: a FIFO restores nothing and does not block" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(@as(c_int, 0), mkfifoat(tmp.dir.handle, "bound", 0o600));
    var reg = try grants.Registry.init(std.testing.allocator, "venom-test", .{});
    defer reg.deinit();
    const before = reg.entries.items.len;
    try load(std.testing.allocator, &reg, tmp.dir.handle, "bound", 0);
    try std.testing.expectEqual(before, reg.entries.items.len);
    try std.testing.expect(!reg.bound_dirty);
}
