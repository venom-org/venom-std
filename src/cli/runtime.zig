const std = @import("std");
const proto = @import("proto");
const iface = @import("iface");
const sys = @import("sys");
const xdg = @import("xdg");
const nowMs = sys.clock.monotonicMs;
const cli = @import("root.zig");
const mcp = @import("mcp.zig");
const Value = std.json.Value;

/// In-process daemon bootstrap, deliberately separate from remote handlers.
/// serve returns only after clean termination. The CLI renders {} on success.
pub const Bootstrap = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        serve: *const fn (*anyopaque, proto.SocketOptions, Value) anyerror!void,
    };

    /// `serve` gets the `serve` verb's params, validated and with defaults
    /// inserted; an empty object when the product declares none.
    pub fn initWithParams(impl: anytype) Bootstrap {
        const T = @typeInfo(@TypeOf(impl)).pointer.child;
        const Contract = struct {
            serve: *const fn (*anyopaque, proto.SocketOptions, Value) anyerror!void,
        };
        iface.assertImplements(Contract, T);
        return .{ .ptr = impl, .vtable = &struct {
            const vt: VTable = .{ .serve = serve };

            fn serve(ptr: *anyopaque, path: proto.SocketOptions, params: Value) anyerror!void {
                return iface.cast(T, ptr).serve(path, params);
            }
        }.vt };
    }
};

/// Cooperative product launcher. Callbacks must use bounded regular-file I/O
/// and return promptly; the runtime cannot interrupt a blocking callback.
/// prepare validates policy/authority/config and returns null to decline, or
/// a 100..60000 ms budget measured from context.started_ms. It must not launch.
/// A product parameter check the schema cannot express returns
/// `context.reject(...)`: an `invalid_params` failure (exit 2), no launch.
/// launch is called at most once; poll observes/reaps a candidate without
/// killing a winner. Neither callback may send the user's mutation or write
/// to stdout. Product owns child lifetime, bounded diagnostics and cleanup.
pub const Startup = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Context = struct {
        allocator: std.mem.Allocator,
        call: cli.Invocation,
        path: proto.SocketOptions,
        started_ms: i64,
        deadline_ms: i64,
        interrupted: ?*const std.atomic.Value(bool),
        /// Set by reject; owned by the runtime.
        rejection: ?*?Local.Failure = null,

        /// Report a malformed input before any launch. The code
        /// must be `invalid_params` or an `invalid_params.*` code the verb
        /// declares; data may borrow allocator. Return the result from prepare.
        pub fn reject(
            ctx: Context,
            code: []const u8,
            message: []const u8,
            data: Value,
        ) error{StartupRejected} {
            if (ctx.rejection) |slot| slot.* = .{ .code = code, .message = message, .data = data };
            return error.StartupRejected;
        }
    };

    pub const Status = enum { pending, failed };

    pub const VTable = struct {
        prepare: *const fn (*anyopaque, Context) anyerror!?u32,
        launch: *const fn (*anyopaque, Context) anyerror!void,
        poll: *const fn (*anyopaque, Context) anyerror!Status,
    };

    pub fn init(impl: anytype) Startup {
        const T = @typeInfo(@TypeOf(impl)).pointer.child;
        iface.assertImplements(VTable, T);
        return .{ .ptr = impl, .vtable = &struct {
            const vt: VTable = .{ .prepare = prepare, .launch = launch, .poll = poll };

            fn prepare(ptr: *anyopaque, ctx: Context) anyerror!?u32 {
                return iface.cast(T, ptr).prepare(ctx);
            }

            fn launch(ptr: *anyopaque, ctx: Context) anyerror!void {
                return iface.cast(T, ptr).launch(ctx);
            }

            fn poll(ptr: *anyopaque, ctx: Context) anyerror!Status {
                return iface.cast(T, ptr).poll(ctx);
            }
        }.vt };
    }
};

/// Product handler interface. `commands` lists the exact wire names served;
/// init preserves that list in its return type for G.run's compile-time check.
/// Returned values may borrow Context.allocator until run returns.
pub const Local = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Context = struct {
        allocator: std.mem.Allocator,
        name: []const u8,
        params: Value,
        path: proto.SocketOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
        interrupted: ?*const std.atomic.Value(bool),
    };

    pub const Failure = struct {
        code: []const u8,
        message: []const u8,
        data: Value = .{ .object = .empty },
    };

    pub const Outcome = union(enum) { result: Value, failure: Failure, status: u8 };
    pub const VTable = struct { call: *const fn (*anyopaque, Context) anyerror!Outcome };

    pub fn init(impl: anytype) struct {
        pub const commands = @typeInfo(@TypeOf(impl)).pointer.child.commands;
        handler: Local,
    } {
        const T = @typeInfo(@TypeOf(impl)).pointer.child;
        iface.assertImplements(VTable, T);
        return .{ .handler = .{ .ptr = impl, .vtable = &struct {
            const vt: VTable = .{ .call = call };

            fn call(ptr: *anyopaque, ctx: Context) anyerror!Outcome {
                return iface.cast(T, ptr).call(ctx);
            }
        }.vt } };
    }
};

pub const Options = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    environ: ?std.process.Environ = null,
    version: []const u8 = "0.0.0",
    bootstrap: ?Bootstrap = null,
    startup: ?Startup = null,
    /// Set by the embedding program's SIGINT handler. No hidden signal-handler
    /// installation or process-global state in this library.
    interrupted: ?*const std.atomic.Value(bool) = null,
    /// MCP transport input for `<tool> mcp`; stdout is its output.
    stdin: std.c.fd_t = 0,
    /// Descriptor underlying stdout, used for interactive terminal checks.
    stdout_fd: std.c.fd_t = 1,
    /// What `doctor` reports when no daemon answers.
    no_daemon: NoDaemon = .{},
    /// Opt in to the shared screens for human output: the `--help` map and
    /// `✕` errors (see `screens`). Null keeps the plain text. `--json` output
    /// is the same either way.
    look: ?cli.screens.Look = null,
    /// `$HOME`, shown as `~` in screen output.
    home: ?[]const u8 = null,
    /// How the human `doctor` report is drawn.
    doctor: DoctorScreen = .{},
    /// The hello capabilities the daemon offers, for the offline `protocol`
    /// listing; pass the same list as the server's hello options.
    caps: []const []const u8 = &.{},
    /// The daemon's event log catalog, for the offline `protocol` listing.
    /// Null lists the shared catalog when the schema has an `events` verb.
    events: ?[]const proto.events.catalog.Entry = null,
    /// `<tool> mcp` says which tools only read: see `mcp.Catalog`.
    read_only_hint: bool = false,
};

/// The human `doctor` report's title and sections. Null name and description
/// take the schema's tool and summary; null sections make one section per
/// check id prefix, in the order the checks come.
pub const DoctorScreen = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    sections: ?[]const cli.screens.Section = null,
};

/// `doctor`'s `unavailable.not_running` error. `fix` is a runnable command
/// (`data.fix`); `message` is the human advice. Null keeps the defaults:
/// fix `<tool> serve`, message "No daemon at the selected socket". A product
/// whose daemon agents must never start sets a fix that starts nothing.
pub const NoDaemon = struct {
    fix: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

/// Run the generated CLI; preserve typed local registration until it has been
/// checked against G's declarations, then erase the implementation pointer.
pub fn run(
    comptime G: type,
    gpa: std.mem.Allocator,
    argv: []const []const u8,
    options: anytype,
) !u8 {
    comptime {
        for (@typeInfo(@TypeOf(options)).@"struct".field_names) |name| {
            if (!@hasField(Options, name) and !std.mem.eql(u8, name, "local"))
                @compileError("cli: unknown run option '" ++ name ++ "'");
        }
        if (@hasField(@TypeOf(options), "local")) {
            const L = @TypeOf(options.local);
            for (G.local_commands) |v| {
                var count: usize = 0;
                for (L.commands) |name| {
                    if (std.mem.eql(u8, name, v.name)) count += 1;
                }
                if (count != 1)
                    @compileError("cli: missing or duplicate local handler for '" ++ v.name ++ "'");
            }
            for (L.commands) |name| {
                if (!G.isProductLocal(name))
                    @compileError("cli: extra local handler '" ++ name ++ "'");
            }
        } else if (G.local_commands.len != 0) @compileError("cli: local handlers required");
    }

    var erased: Options = .{ .stdout = options.stdout, .stderr = options.stderr };
    inline for (@typeInfo(Options).@"struct".field_names) |name| {
        if (@hasField(@TypeOf(options), name)) @field(erased, name) = @field(options, name);
    }

    const handler: ?Local = if (@hasField(@TypeOf(options), "local"))
        options.local.handler
    else
        null;

    return runLocal(G, gpa, argv, erased, handler);
}

/// The commands the runtime answers in-process. Product-local commands
/// are matched first; anything else goes to the daemon.
const Builtin = enum { serve, mcp, completions, docs, protocol };

fn runLocal(
    comptime G: type,
    gpa: std.mem.Allocator,
    argv: []const []const u8,
    options: Options,
    local: ?Local,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const call = try G.parse(a, argv);
    if (call.failure) |f| return usageFailure(G, a, options, call, f);
    if (call.help) return showHelp(G, a, options, call);

    const path: proto.SocketOptions = .{
        .socket = if (call.server) |name| xdg.serverSocket(
            a,
            G.schema.tool,
            name,
            .{ .environ = options.environ, .uid = std.c.getuid() },
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return transportFailure(G, a, options, call, .{ .environ = options.environ }, err);
        } else call.socket,
        .environ = options.environ,
    };
    // Registration is checked at compile time by G.run.
    if (G.isProductLocal(call.name)) return callLocal(G, a, options, call, path, local.?);
    if (std.meta.stringToEnum(Builtin, call.name)) |builtin| return switch (builtin) {
        .serve => serveDaemon(G, a, options, call, path),
        .mcp => serveMcp(G, gpa, options, path),
        .completions => writeCompletions(G, a, options, call),
        .docs => docs(G, a, call, options),
        .protocol => writeProtocol(G, a, options, call),
    };

    return remote(G, gpa, a, call, path, options) catch |err| {
        if (err == error.WriteFailed or err == error.OutOfMemory) return err;
        return transportFailure(G, a, options, call, path, err);
    };
}

fn usageFailure(
    comptime G: type,
    a: std.mem.Allocator,
    options: Options,
    call: cli.Invocation,
    f: cli.Failure,
) !u8 {
    if (options.look) |look| if (!call.json) {
        const title = if (f.param) |p|
            try std.fmt.allocPrint(a, "{s}: {s}", .{ f.message, p })
        else
            f.message;
        const next = try std.fmt.allocPrint(a, "{s} --help lists the groups", .{G.schema.tool});
        try cli.screens.writeError(
            options.stderr,
            look,
            .{ .title = title, .code = f.code, .next = next, .home = options.home },
        );
        try options.stderr.flush();
        return proto.errors.exitCode(f.code);
    };
    return failure(
        a,
        options,
        call.json,
        f.code,
        f.message,
        if (f.param) |p| try dataParam(a, p) else null,
    );
}

fn showHelp(comptime G: type, a: std.mem.Allocator, options: Options, call: cli.Invocation) !u8 {
    if (options.look) |look| if (!call.json) {
        try G.writeHelp(a, options.stdout, look, options.version, call.name);
        try options.stdout.flush();
        return 0;
    };
    const text = try G.help(a, call.name);
    if (call.json)
        try line(a, options.stdout, .{ .help = text })
    else
        try options.stdout.writeAll(text);
    return 0;
}

/// Run a product-local command and check what it returns against its verb.
fn callLocal(
    comptime G: type,
    a: std.mem.Allocator,
    options: Options,
    call: cli.Invocation,
    path: proto.SocketOptions,
    handler: Local,
) !u8 {
    if (G.isInteractive(call.name) and
        (std.c.isatty(options.stdin) != 1 or std.c.isatty(options.stdout_fd) != 1))
        return failure(
            a,
            options,
            call.json,
            "unsupported.terminal",
            "command needs a terminal on stdin and stdout",
            .{ .object = .empty },
        );
    const outcome = handler.vtable.call(
        handler.ptr,
        .{
            .allocator = a,
            .name = call.name,
            .params = call.params,
            .path = path,
            .stdout = options.stdout,
            .stderr = options.stderr,
            .interrupted = options.interrupted,
        },
    ) catch |err| {
        if (err == error.OutOfMemory or err == error.WriteFailed) return err;
        // The error's name is the only clue a user report can carry.
        var data: Value = .{ .object = .empty };
        try data.object.put(a, "error", .{ .string = @errorName(err) });
        return failure(a, options, call.json, "internal.local", "local handler failed", data);
    };

    switch (outcome) {
        .status => |status| return if (status <= 11)
            status
        else
            try failure(
                a,
                options,
                call.json,
                "internal.local",
                "invalid local exit status",
                .{ .object = .empty },
            ),
        .failure => |f| {
            const declared = declares(call.verb.?, f.code) or
                (proto.errors.knownCode(f.code) and std.mem.indexOfScalar(u8, f.code, '.') == null);
            if (!declared)
                return failure(
                    a,
                    options,
                    call.json,
                    "internal.local",
                    "undeclared local error code",
                    .{ .object = .empty },
                );
            return failure(a, options, call.json, f.code, f.message, f.data);
        },
        .result => |result| {
            var value = result;
            var result_path: proto.schema.Path = .{ .gpa = a };
            if (try proto.schema.validateValue(
                a,
                call.verb.?.result,
                &value,
                &result_path,
                false,
            ) != null) return failure(
                a,
                options,
                call.json,
                "internal.result",
                "local result does not match schema",
                .{ .object = .empty },
            );
            if (call.json or value != .object or value.object.count() != 0)
                try line(a, options.stdout, value);
            return exitStatus(call.verb.?, value);
        },
    }
}

fn serveDaemon(
    comptime G: type,
    a: std.mem.Allocator,
    options: Options,
    call: cli.Invocation,
    path: proto.SocketOptions,
) !u8 {
    const b = options.bootstrap orelse return failure(
        a,
        options,
        call.json,
        "unsupported.bootstrap",
        "no daemon bootstrap registered",
        null,
    );
    b.vtable.serve(b.ptr, path, call.params) catch |err|
        return transportFailure(G, a, options, call, path, err);
    try line(a, options.stdout, struct {}{});
    return 0;
}

fn serveMcp(
    comptime G: type,
    gpa: std.mem.Allocator,
    options: Options,
    path: proto.SocketOptions,
) !u8 {
    try mcp.serve(
        G,
        gpa,
        .{
            .input = options.stdin,
            .output = options.stdout,
            .path = path,
            .version = options.version,
            .interrupted = options.interrupted,
            .read_only_hint = options.read_only_hint,
        },
    );
    return 0;
}

fn writeCompletions(
    comptime G: type,
    a: std.mem.Allocator,
    options: Options,
    call: cli.Invocation,
) !u8 {
    const shell = std.meta.stringToEnum(
        cli.completions.Shell,
        proto.json.str(call.params, "shell").?,
    ).?;
    var out: std.Io.Writer.Allocating = .init(a);
    try cli.completions.write(G, a, &out.writer, shell);
    return content(a, options, call.json, out.written());
}

fn writeProtocol(
    comptime G: type,
    a: std.mem.Allocator,
    options: Options,
    call: cli.Invocation,
) !u8 {
    const listing = try G.listing(a, options.version, options.caps, options.events);
    if (call.json)
        try line(a, options.stdout, listing)
    else
        try proto.listing.writeTable(options.stdout, listing);
    try options.stdout.flush();
    return 0;
}

/// Whether `verb` declares the error `code`.
fn declares(verb: *const proto.schema.Verb, code: []const u8) bool {
    for (verb.errors) |e| if (std.mem.eql(u8, code, e.code)) return true;
    return false;
}

/// A successful call's exit status: 0, or the result field the verb names.
fn exitStatus(verb: *const proto.schema.Verb, value: Value) u8 {
    return switch (verb.exit) {
        .standard => 0,
        .result => |field| @intCast(value.object.get(field).?.integer),
    };
}

/// The client options every CLI connection uses.
fn clientOptions(
    comptime G: type,
    path: proto.SocketOptions,
    version: []const u8,
) proto.ClientOptions {
    return .{
        .tool = G.schema.tool,
        .path = path,
        .hello = .{
            .identity = .{ .name = G.schema.tool, .version = version },
            .caps = &.{"cancel"},
        },
    };
}

fn remote(
    comptime G: type,
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    call: cli.Invocation,
    path: proto.SocketOptions,
    options: Options,
) !u8 {
    const started_ms = nowMs();
    var used_startup = false;
    var client = proto.Client.init(gpa, clientOptions(G, path, options.version)) catch |err| blk: {
        if (err != error.NotRunning) return err;
        const policy = G.startup_policy orelse return err;
        if (!std.mem.eql(u8, call.name, policy.verb)) return err;
        const hook = options.startup orelse return err;
        used_startup = true;
        var rejection: ?Local.Failure = null;
        break :blk start(G, gpa, a, call, path, options, hook, started_ms, &rejection) catch |e| {
            if (e != error.StartupRejected) return e;
            const f = rejection orelse return failure(
                a,
                options,
                call.json,
                "internal",
                "startup rejection without a failure",
                null,
            );
            const class = "invalid_params";
            const declared = std.mem.eql(u8, f.code, class) or
                (std.mem.startsWith(u8, f.code, class ++ ".") and declares(call.verb.?, f.code));
            if (!declared)
                return failure(
                    a,
                    options,
                    call.json,
                    "internal",
                    "undeclared startup rejection code",
                    null,
                );
            return failure(a, options, call.json, f.code, f.message, f.data);
        };
    };

    defer client.deinit();
    client.waitHello(.{ .stopped = options.interrupted }) catch |err| switch (err) {
        error.Interrupted => return failure(
            a,
            options,
            call.json,
            "cancelled",
            "interrupted",
            null,
        ),
        error.DeniedToken => {
            var data: Value = .{ .object = .empty };
            try data.object.put(
                a,
                "reason",
                .{ .string = @tagName(client.token_failure orelse .invalid) },
            );
            return failure(
                a,
                options,
                call.json,
                "denied.token",
                "token authentication failed",
                data,
            );
        },
        else => return err,
    };

    // doctor gets the compiled digest unless the caller chose one.
    var params = call.params;
    if (std.mem.eql(u8, call.name, "doctor") and proto.json.get(params, "client_schema") == null) {
        const compiled = try G.digest(gpa);
        try params.object.put(a, "client_schema", .{ .string = try a.dupe(u8, &compiled) });
    }

    if (used_startup and interrupted(options)) return error.Cancelled;
    client.request(@as(i64, 2), call.name, params) catch |err| return if (used_startup)
        error.StartupResult
    else
        err;

    var cancelling = false;
    var cancel_deadline: i64 = 0;
    while (true) {
        if (interrupted(options) and !cancelling) {
            if (!client.connection.hasCap("cancel"))
                return failure(a, options, call.json, "cancelled", "interrupted", null);
            try client.request(@as(i64, 3), "cancel", .{ .id = @as(i64, 2) });
            cancelling = true;
            cancel_deadline = nowMs() + 10_000;
        }
        if (cancelling and nowMs() >= cancel_deadline)
            return failure(a, options, call.json, "cancelled", "interrupted", null);
        const msg = (client.receive(
            100,
        ) catch |err| return if (used_startup) error.StartupResult else err) orelse continue;
        if (msg != .ndjson) return error.InvalidResponse;
        var response = try proto.Response.parse(gpa, msg.ndjson);
        defer response.deinit();
        if (response.id) |id| {
            if (id.eql(.{ .integer = 3 }) and cancelling) continue;
            if (!id.eql(.{ .integer = 2 })) return error.InvalidResponse;
        } else if (response.body != .@"error") return error.InvalidResponse;
        var response_arena = std.heap.ArenaAllocator.init(gpa);
        defer response_arena.deinit();
        var shown = options;
        shown.doctor.name = options.doctor.name orelse G.schema.tool;
        shown.doctor.description = options.doctor.description orelse G.schema.summary;
        if (try render(
            response_arena.allocator(),
            call.verb.?,
            call.json,
            response.body,
            shown,
        )) |status| return status;
    }
}

// Only a missing initial connection reaches this path. Readiness uses normal
// owner authentication and ping; the caller's mutation is sent afterwards once.
fn start(
    comptime G: type,
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    call: cli.Invocation,
    path: proto.SocketOptions,
    options: Options,
    hook: Startup,
    started_ms: i64,
    rejection: *?Local.Failure,
) !proto.Client {
    const resolved = try selectedSocket(a, G.schema.tool, path);
    _ = try proto.os.address(resolved);
    var ctx: Startup.Context = .{
        .allocator = a,
        .call = call,
        .path = .{ .socket = resolved, .environ = path.environ },
        .started_ms = started_ms,
        .deadline_ms = started_ms + 60_000,
        .interrupted = options.interrupted,
        .rejection = rejection,
    };

    try startupCheck(ctx);
    const budget = try hook.vtable.prepare(hook.ptr, ctx) orelse return error.NotRunning;
    if (budget < 100 or budget > 60_000) return error.StartupConfig;
    ctx.deadline_ms = started_ms + budget;
    try startupCheck(ctx);
    var failed = false;
    hook.vtable.launch(hook.ptr, ctx) catch |err| {
        if (err != error.AlreadyRunning and err != error.StartupFailed) return err;
        failed = err == error.StartupFailed;
    };

    var delay: i32 = 5;
    while (true) {
        startupCheck(ctx) catch |err| return if (err == error.StartupDeadline and
            failed) error.StartupFailed else err;
        failed = (try hook.vtable.poll(hook.ptr, ctx)) == .failed or failed;
        startupCheck(ctx) catch |err| return if (err == error.StartupDeadline and
            failed) error.StartupFailed else err;
        if (proto.Client.init(gpa, clientOptions(G, ctx.path, options.version))) |connected| {
            var client = connected;
            client.connection.deadline_ms = ctx.deadline_ms;
            var retained = false;
            defer if (!retained) client.deinit();
            client.waitHello(try startupWait(ctx)) catch |err| return startupError(err);
            try startupCheck(ctx);
            var response = client.call(1, "ping", struct {}{}, try startupWait(ctx)) catch |err|
                return startupError(err);
            defer response.deinit();
            if (response.body != .ok or
                response.body.ok != .object or
                response.body.ok.object.count() != 0) return error.InvalidResponse;
            try startupCheck(ctx);
            retained = true;
            return client;
        } else |err| switch (err) {
            // A candidate that exits between our connect and the owner file
            // read leaves no owner file: not ready yet, as with no socket;
            // `poll` reports why it exited.
            error.NotRunning, error.FileNotFound => {},
            else => return err,
        }
        if (nowMs() >= ctx.deadline_ms)
            return if (failed)
                error.StartupFailed
            else
                error.StartupDeadline;
        // poll without descriptors is a bounded, interruptible backoff.
        var fds: [1]std.c.pollfd = undefined;
        try startupCheck(ctx);
        _ = std.c.poll(&fds, 0, @intCast(@min(delay, @max(0, ctx.deadline_ms - nowMs()))));
        delay = @min(delay * 2, 100);
    }
}

/// The selected socket as an absolute path (relative selections join the cwd).
fn selectedSocket(a: std.mem.Allocator, tool: []const u8, path: proto.SocketOptions) ![]const u8 {
    const selected = try proto.os.socketPath(a, tool, path);
    if (std.fs.path.isAbsolute(selected)) return selected;
    var cwd: [4096]u8 = undefined;
    if (std.c.getcwd(&cwd, cwd.len) == null) return error.InvalidPath;
    return std.fs.path.join(a, &.{ std.mem.sliceTo(&cwd, 0), selected });
}

fn startupCheck(ctx: Startup.Context) !void {
    if (ctx.interrupted) |flag| if (flag.load(.monotonic)) return error.Cancelled;
    if (nowMs() >= ctx.deadline_ms) return error.StartupDeadline;
}

/// A wait that ends at the startup deadline or on an interrupt.
fn startupWait(ctx: Startup.Context) !proto.Client.Wait {
    try startupCheck(ctx);
    return .{
        .timeout_ms = @intCast(@min(ctx.deadline_ms - nowMs(), std.math.maxInt(i32))),
        .stopped = ctx.interrupted,
    };
}

/// The startup error for a wait that ended early.
fn startupError(err: anyerror) anyerror {
    return switch (err) {
        error.Timeout => error.StartupDeadline,
        error.Interrupted => error.Cancelled,
        else => err,
    };
}

fn interrupted(options: Options) bool {
    return if (options.interrupted) |flag| flag.load(.monotonic) else false;
}

fn content(a: std.mem.Allocator, options: Options, json: bool, text: []const u8) !u8 {
    if (json)
        try line(a, options.stdout, .{ .content = text })
    else
        try options.stdout.writeAll(text);
    try options.stdout.flush();
    return 0;
}

/// Local `docs`: print one document, or write every page into a directory.
fn docs(comptime G: type, a: std.mem.Allocator, call: cli.Invocation, options: Options) !u8 {
    const man = std.mem.eql(u8, proto.json.str(call.params, "format").?, "man");
    const directory = proto.json.str(call.params, "directory") orelse {
        var out: std.Io.Writer.Allocating = .init(a);
        if (man)
            try cli.docs.writeMan(G, &out.writer)
        else
            try cli.docs.writeMarkdown(G, &out.writer);
        return content(a, options, call.json, out.written());
    };

    const pages: []const cli.docs.Page = if (man) try cli.docs.manPages(G, a) else blk: {
        var out: std.Io.Writer.Allocating = .init(a);
        try cli.docs.writeMarkdown(G, &out.writer);
        break :blk &.{
            .{
                .name = try std.fmt.allocPrint(a, "{s}.md", .{G.schema.tool}),
                .content = out.written(),
            },
        };
    };

    const dir_z = try a.dupeSentinel(u8, directory, 0);
    const dfd = std.c.open(dir_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (dfd < 0)
        return failure(
            a,
            options,
            call.json,
            "invalid_params.directory",
            "directory does not exist or is not a directory",
            try dataParam(a, "directory"),
        );

    defer _ = std.c.close(dfd);
    var files: std.ArrayList([]const u8) = .empty;
    for (pages) |page| {
        const path = try std.fs.path.join(a, &.{ directory, page.name });
        writeFile(dfd, try a.dupeSentinel(u8, page.name, 0), page.content) catch {
            var data: Value = .{ .object = .empty };
            try data.object.put(a, "path", .{ .string = path });
            return failure(
                a,
                options,
                call.json,
                "failed.docs_write",
                "could not write documentation file",
                data,
            );
        };
        try files.append(a, path);
    }

    if (call.json)
        try line(a, options.stdout, .{ .files = files.items })
    else for (files.items) |f| try options.stdout.print("{s}\n", .{f});

    try options.stdout.flush();
    return 0;
}

fn writeFile(dfd: std.c.fd_t, name: [:0]const u8, bytes: []const u8) !void {
    const fd = std.c.openat(
        dfd,
        name,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0o644),
    );
    if (fd < 0) return error.WriteFailed;
    defer _ = std.c.close(fd);
    sys.fs.writeAll(fd, bytes) catch return error.WriteFailed;
}

/// Human rendering of the standard bundle's results:
/// `skill` prints only its content; `doctor` is the shared doctor screen;
/// `protocol.get` is the listing table.
fn human(a: std.mem.Allocator, options: Options, verb: []const u8, value: Value) !bool {
    const writer = options.stdout;
    if (std.mem.eql(u8, verb, "skill")) {
        try writer.writeAll(value.object.get("content").?.string);
        return true;
    }
    if (std.mem.eql(u8, verb, proto.listing.name)) {
        const listing = try std.json.parseFromValueLeaky(
            proto.listing.Listing,
            a,
            value,
            .{ .ignore_unknown_fields = true },
        );
        try proto.listing.writeTable(writer, listing);
        return true;
    }
    if (std.mem.eql(u8, verb, "doctor")) {
        const items = try cli.screens.parseDoctor(a, value);
        try cli.screens.writeDoctor(writer, options.look orelse .{ .tty = false }, .{
            .name = options.doctor.name orelse "",
            .version = options.version,
            .description = options.doctor.description orelse "",
            .sections = options.doctor.sections orelse try prefixSections(a, items),
            .items = items,
            .home = options.home,
            .verbose_flag = false,
        });
        return true;
    }
    return false;
}

/// One section per check id prefix (before the first `.`), in first-seen
/// order, titled with the prefix in capitals.
fn prefixSections(
    a: std.mem.Allocator,
    items: []const cli.screens.Item,
) ![]const cli.screens.Section {
    var out: std.ArrayList(cli.screens.Section) = .empty;
    next: for (items) |it| {
        const prefix = it.id[0 .. std.mem.indexOfScalar(u8, it.id, '.') orelse it.id.len];
        for (out.items) |sec| if (std.mem.eql(u8, sec.prefixes[0], prefix)) continue :next;
        const prefixes = try a.alloc([]const u8, 1);
        prefixes[0] = prefix;
        try out.append(
            a,
            .{ .title = try std.ascii.allocUpperString(a, prefix), .prefixes = prefixes },
        );
    }
    return out.items;
}

/// Validate even a daemon's successful payloads, including suppressed stream
/// finals, before reporting success or applying result exit passthrough.
pub fn render(
    a: std.mem.Allocator,
    verb: *const proto.schema.Verb,
    json: bool,
    body: proto.Response.Body,
    options: Options,
) !?u8 {
    switch (body) {
        .@"error" => |e| return try failure(a, options, json, e.code, e.message, e.data),
        .item, .ok => |v| {
            if (body == .item and !verb.streams) return error.InvalidResponse;
            const t = if (body == .item) verb.item.? else verb.result;
            var value = v;
            var path: proto.schema.Path = .{ .gpa = a };
            const invalid = if (body == .item and std.mem.eql(u8, verb.name, "events"))
                try proto.events.validateItem(a, t, value)
            else
                try proto.schema.validateValue(a, t, &value, &path, false);
            if (invalid != null)
                return try failure(
                    a,
                    options,
                    json,
                    "internal.result",
                    "daemon result does not match schema",
                    null,
                );
            if (body == .item or !verb.streams) {
                if (json or
                    !try human(
                        a,
                        options,
                        verb.name,
                        value,
                    )) try line(a, options.stdout, value) else try options.stdout.flush();
            }
            if (body == .item) return null;
            return exitStatus(verb, value);
        },
    }
}

pub fn line(a: std.mem.Allocator, writer: *std.Io.Writer, value: anytype) !void {
    const bytes = try proto.json.omitNull(a, value);
    defer a.free(bytes);
    try writer.writeAll(bytes);
    try writer.writeByte('\n');
    try writer.flush();
}

fn dataParam(a: std.mem.Allocator, param: []const u8) !Value {
    var value: Value = .{ .object = .empty };
    try value.object.put(a, "param", .{ .string = param });
    return value;
}

fn failure(
    a: std.mem.Allocator,
    options: Options,
    json: bool,
    code: []const u8,
    message: []const u8,
    data: ?Value,
) !u8 {
    if (options.look) |look| if (!json) {
        // Well-known data members become labelled lines.
        const param = nonEmpty(proto.json.str(data, "param"));
        const title = if (param) |p|
            try std.fmt.allocPrint(a, "{s}: {s}", .{ message, p })
        else
            message;
        defer if (param != null) a.free(title);
        const log_lines = try logLines(a, data);
        defer a.free(log_lines);
        const where = try location(a, data);
        defer if (where) |w| a.free(w);
        try cli.screens.writeError(
            options.stderr,
            look,
            .{
                .title = title,
                .code = code,
                .path = where,
                .key = nonEmpty(proto.json.str(data, "key")),
                .why = why(data),
                .log = proto.json.str(data, "log"),
                .log_lines = log_lines,
                .fix = proto.json.str(data, "fix") orelse "",
                .home = options.home,
            },
        );
        try options.stderr.flush();
        return proto.errors.exitCode(code);
    };

    if (json) try line(
        a,
        options.stdout,
        .{ .@"error" = .{ .code = code, .message = message, .data = data } },
    ) else {
        try options.stderr.print("{s}\n", .{message});
        // `<path>:<line>:<column>: <key>: <why>`, as compilers print a
        // position; parts the data lacks are left out.
        const where = try location(a, data);
        defer if (where) |w| a.free(w);
        var first = true;
        for ([_]?[]const u8{
            where,
            nonEmpty(proto.json.str(data, "key")),
            nonEmpty(why(data)),
        }) |part| if (part) |p| {
            try options.stderr.print("{s}{s}", .{ if (first) "" else ": ", p });
            first = false;
        };
        if (!first) try options.stderr.writeAll("\n");
    }

    return proto.errors.exitCode(code);
}

/// Error data's `why`, or else its `error` (the name of the error a local
/// handler returned), borrowed from `data`.
fn why(data: ?Value) ?[]const u8 {
    return proto.json.str(data, "why") orelse proto.json.str(data, "error");
}

fn nonEmpty(text: ?[]const u8) ?[]const u8 {
    const t = text orelse return null;
    return if (t.len == 0) null else t;
}

/// Error data's `path`, with its `line` and `column` when it has them:
/// `<path>:<line>:<column>`. Owned by the caller.
fn location(a: std.mem.Allocator, data: ?Value) !?[]const u8 {
    const path = proto.json.str(data, "path") orelse return null;
    const obj = data.?.object;
    const at_line = obj.get("line") orelse return try a.dupe(u8, path);
    if (at_line != .integer) return try a.dupe(u8, path);
    const at_column = obj.get("column");
    if (at_column != null and at_column.? == .integer)
        return try std.fmt.allocPrint(
            a,
            "{s}:{d}:{d}",
            .{ path, at_line.integer, at_column.?.integer },
        );
    return try std.fmt.allocPrint(a, "{s}:{d}", .{ path, at_line.integer });
}

/// The string members of error data's `log_lines` array, borrowed from
/// `data`; the slice is owned by the caller.
fn logLines(a: std.mem.Allocator, data: ?Value) ![]const []const u8 {
    const obj = data orelse return &.{};
    if (obj != .object) return &.{};
    const v = obj.object.get("log_lines") orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    for (v.array.items) |item| if (item == .string) try out.append(a, item.string);
    return try out.toOwnedSlice(a);
}

/// Stable error code for a client transport failure (shared with MCP).
pub fn transportCode(err: anyerror) []const u8 {
    return switch (err) {
        error.StartupConfig => "invalid_params.startup_config",
        error.StartupContext => "denied.startup_context",
        error.StartupFailed => "unavailable.startup_failed",
        error.StartupDeadline => "unavailable.startup_deadline",
        error.StartupResult => "unavailable.startup_result",
        error.Cancelled => "cancelled",
        error.DeniedToken => "denied.token",
        error.InsecurePath => "denied.insecure_path",
        error.AlreadyRunning => "conflict.already_running",
        error.NotASocket => "conflict.not_a_socket",
        error.NotRunning,
        error.ConnectFailed,
        error.WouldBlock,
        error.Disconnected,
        => "unavailable.not_running",
        error.PathTooLong => "unavailable.path_too_long",
        error.InvalidPath, error.InvalidToolName => "invalid_params.socket",
        error.InvalidServer => "invalid_params.server",
        error.VersionMismatch => "protocol.version_mismatch",
        error.InvalidResponse,
        error.InvalidHello,
        error.BadFrame,
        error.BadPreamble,
        => "protocol.invalid_response",
        error.TooLarge => "protocol.too_large",
        error.Timeout => "timeout",
        error.OutOfMemory => "internal",
        else => "failed",
    };
}

/// Message for a client transport failure (shared with MCP). An insecure
/// path names the socket folder, what it must be and what was found there.
pub fn transportMessage(
    a: std.mem.Allocator,
    tool: []const u8,
    path: proto.SocketOptions,
    err: anyerror,
) ![]const u8 {
    const code = transportCode(err);
    if (std.mem.eql(u8, code, not_running)) return "No daemon at the selected socket";
    if (std.mem.eql(u8, code, insecure_path))
        return insecureMessage(a, tool, path) catch |e| if (e == error.OutOfMemory)
            e
        else
            "Insecure socket path: its folder and files must be owned by you and private";
    return @errorName(err);
}

const insecure_path = "denied.insecure_path";

fn insecureMessage(a: std.mem.Allocator, tool: []const u8, path: proto.SocketOptions) ![]const u8 {
    const socket = try selectedSocket(a, tool, path);
    const raw = std.fs.path.dirname(socket) orelse "/";
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    const dir = if (trimmed.len == 0) "/" else trimmed;
    const generic = try std.fmt.allocPrint(
        a,
        "Insecure socket path {s}: its folder and files must be owned by you and private",
        .{socket},
    );
    const z = try a.dupeSentinel(u8, dir, 0);
    const st = proto.os.statAt(std.c.AT.FDCWD, z, std.c.AT.SYMLINK_NOFOLLOW) catch return generic;
    return try insecureFolder(a, dir, st.mode, st.uid, std.c.getuid()) orelse generic;
}

/// The folder message when the folder itself fails the check, else null.
fn insecureFolder(
    a: std.mem.Allocator,
    dir: []const u8,
    mode: u32,
    uid: u32,
    me: u32,
) !?[]const u8 {
    const kind = mode & std.c.S.IFMT;
    const perm = mode & 0o7777;
    const head = "Socket folder {s} must be a directory owned by you with mode 0700 (found ";
    return switch (kind) {
        std.c.S.IFDIR => if (uid != me)
            try std.fmt.allocPrint(a, head ++ "owner uid {d}, mode {o:0>4})", .{ dir, uid, perm })
        else if (perm & 0o077 != 0)
            try std.fmt.allocPrint(a, head ++ "mode {o:0>4})", .{ dir, perm })
        else
            null,
        std.c.S.IFLNK => try std.fmt.allocPrint(a, head ++ "a symlink)", .{dir}),
        else => try std.fmt.allocPrint(a, head ++ "not a directory)", .{dir}),
    };
}

/// Data for a client transport failure (shared with MCP):
/// `unavailable.not_running` names the absolute selected socket
/// (never a token or environment); startup errors carry empty data.
pub fn transportData(
    a: std.mem.Allocator,
    tool: []const u8,
    path: proto.SocketOptions,
    err: anyerror,
) !?Value {
    const code = transportCode(err);
    if (std.mem.eql(u8, code, not_running)) {
        var d: Value = .{ .object = .empty };
        const socket = selectedSocket(a, tool, path) catch |e| return if (e == error.OutOfMemory)
            e
        else
            d;
        try d.object.put(a, "socket", .{ .string = socket });
        return d;
    }
    return if (std.mem.indexOf(u8, code, "startup_") != null) .{ .object = .empty } else null;
}

const not_running = "unavailable.not_running";

fn transportFailure(
    comptime G: type,
    a: std.mem.Allocator,
    options: Options,
    call: cli.Invocation,
    path: proto.SocketOptions,
    err: anyerror,
) !u8 {
    const code = transportCode(err);
    var data = try transportData(a, G.schema.tool, path, err);
    var message = try transportMessage(a, G.schema.tool, path, err);
    // A failed doctor connection is still a transport error, with a runnable
    // fix rather than a fabricated doctor report. A missing daemon gets the
    // product's fix and message (by default, start it); other path errors
    // get a diagnostic.
    if (std.mem.eql(u8, call.name, "doctor")) {
        if (data == null) data = .{ .object = .empty };
        const fix = if (std.mem.eql(u8, code, not_running)) fix: {
            if (options.no_daemon.message) |m| message = m;
            break :fix options.no_daemon.fix orelse try std.fmt.allocPrint(
                a,
                "{s} serve",
                .{G.schema.tool},
            );
        } else "ls -ld -- \"${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}\"";
        try data.?.object.put(a, "fix", .{ .string = fix });
    }
    return failure(a, options, call.json, code, message, data);
}

test "insecure socket folder message names what was expected and found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = std.c.S.IFDIR;
    try std.testing.expectEqualStrings(
        "Socket folder /r/x must be a directory owned by you with mode 0700 (found mode 0755)",
        (try insecureFolder(a, "/r/x", dir | 0o755, 7, 7)).?,
    );
    try std.testing.expectEqualStrings(
        "Socket folder /r/x must be a directory owned by you with mode 0700 (found owner uid 0, " ++
            "mode 0700)",
        (try insecureFolder(a, "/r/x", dir | 0o700, 0, 7)).?,
    );
    try std.testing.expectEqualStrings(
        "Socket folder /r/x must be a directory owned by you with mode 0700 (found a symlink)",
        (try insecureFolder(a, "/r/x", std.c.S.IFLNK | 0o777, 7, 7)).?,
    );
    try std.testing.expect(try insecureFolder(a, "/r/x", dir | 0o700, 7, 7) == null);
}
