const std = @import("std");
const Compile = std.Build.Step.Compile;
const Run = std.Build.Step.Run;

/// A build module: the modules it imports and whether it links libc. Its root
/// is `src/<name>/root.zig`, or `src/iface.zig` for `iface`.
pub const Module = struct {
    name: []const u8,
    imports: []const []const u8 = &.{},
    libc: bool = false,
};

/// Modules exposed to dependents. Each one is importable on its own:
/// `dep.module("proto")`, `dep.module("cfg")`, and so on.
pub const modules = [_]Module{
    .{ .name = "iface" },
    .{ .name = "sys", .libc = true },
    .{ .name = "proto", .imports = &.{ "iface", "sys", "xdg" }, .libc = true },
    .{ .name = "cfg", .imports = &.{ "iface", "proto", "xdg" } },
    .{ .name = "cli", .imports = &.{ "iface", "sys", "xdg", "proto" } },
    .{ .name = "log", .imports = &.{ "iface", "sys" }, .libc = true },
    .{ .name = "secrets", .imports = &.{ "iface", "proto", "cli", "cfg" }, .libc = true },
    .{ .name = "xdg", .imports = &.{ "iface", "sys" }, .libc = true },
    .{ .name = "supervisor", .imports = &.{ "iface", "sys", "log" }, .libc = true },
    .{ .name = "app", .imports = &.{ "iface", "xdg", "proto" }, .libc = true },
};

/// Options for `addConformance`.
pub const ConformanceOptions = struct {
    /// venom-std's `conformance/agent_contract.py`, e.g.
    /// `b.dependency("venom_std", .{}).path("conformance/agent_contract.py")`.
    suite: std.Build.LazyPath,
    /// The product binary (daemon and CLI in one).
    exe: *Compile,
    /// The product's JSON profile (see the suite's docstring).
    profile: std.Build.LazyPath,
};

/// Run the agent-contract conformance suite against a
/// product binary. Products call it from their build.zig:
///
///     const check = @import("venom_std").addConformance(b, .{ ... });
///     b.step("test-conformance", "...").dependOn(&check.step);
///
/// Needs `python3` on PATH. The run fails unless every checklist item passes.
pub fn addConformance(b: *std.Build, options: ConformanceOptions) *Run {
    const run = python(b, &.{
        .{ .file = options.suite },
        .{ .exe = options.exe },
        .{ .file = options.profile },
    }, 0);
    run.setName(b.fmt("conformance {s}", .{options.exe.name}));
    return run;
}

const Arg = union(enum) {
    file: std.Build.LazyPath,
    exe: *Compile,
    text: []const u8,
};

/// `python3 args...`, run every time, expecting exit code `exit`.
fn python(b: *std.Build, args: []const Arg, exit: u8) *Run {
    const run = b.addSystemCommand(&.{"python3"});
    for (args) |arg| switch (arg) {
        .file => |path| run.addFileArg(path),
        .exe => |exe| run.addArtifactArg(exe),
        .text => |text| run.addArg(text),
    };
    run.has_side_effects = true;
    run.expectExitCode(exit);
    return run;
}

/// The conformance suite must fail `test/conformance/<profile>` against `exe`,
/// printing `expected`.
fn canary(b: *std.Build, exe: *Compile, profile: []const u8, expected: []const u8) *Run {
    const suite = b.path("conformance/agent_contract.py");
    const run = python(b, &.{
        .{ .file = suite },
        .{ .exe = exe },
        .{ .file = b.path(b.fmt("test/conformance/{s}", .{profile})) },
    }, 1);
    run.setName(b.fmt("conformance canary {s}", .{profile}));
    run.expectStdOutMatch(expected);
    return run;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_step = b.step("test", "Run all tests (unit, leak canary, consumer)");
    const unit_step = b.step("test-unit", "Run every module's unit tests");
    test_step.dependOn(unit_step);

    for (modules) |m| {
        const root = if (std.mem.eql(u8, m.name, "iface"))
            "src/iface.zig"
        else
            b.fmt("src/{s}/root.zig", .{m.name});
        const mod = b.addModule(m.name, .{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
        });
        if (m.libc) mod.link_libc = true;

        const tests = b.addTest(.{ .name = m.name, .root_module = mod });
        unit_step.dependOn(&b.addRunArtifact(tests).step);
    }
    // Every module exists before any import names one.
    for (modules) |m| {
        const mod = b.modules.get(m.name).?;
        for (m.imports) |name| mod.addImport(name, b.modules.get(name).?);
    }

    const echo = b.addExecutable(.{
        .name = "venom-echo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/echo/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "cli", .module = b.modules.get("cli").? },
                .{ .name = "proto", .module = b.modules.get("proto").? },
                .{ .name = "cfg", .module = b.modules.get("cfg").? },
                .{ .name = "log", .module = b.modules.get("log").? },
                .{ .name = "supervisor", .module = b.modules.get("supervisor").? },
                .{ .name = "xdg", .module = b.modules.get("xdg").? },
            },
        }),
    });
    b.installArtifact(echo);
    // venom-echo's own handlers (counter, sleep) against the real dispatcher.
    const echo_tests = b.addTest(.{ .name = "venom-echo", .root_module = echo.root_module });
    unit_step.dependOn(&b.addRunArtifact(echo_tests).step);
    const cli_fixture = b.addExecutable(.{
        .name = "test-cli-client",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/cli/client.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "cli", .module = b.modules.get("cli").? }},
        }),
    });

    // The Python suites and conformance canaries, each against venom-echo.
    const suite = b.path("conformance/agent_contract.py");
    const profile = b.path("conformance/venom-echo.json");
    // Products can exercise all stream checks using events alone.
    const events_profile = b.path("conformance/venom-echo-events.json");
    const Check = struct {
        step: []const u8,
        description: []const u8,
        runs: []const *Run,
    };
    const checks = [_]Check{
        .{
            .step = "test-cli",
            .description = "Exercise generated CLI over a real socket and reject invalid manifests",
            .runs = &.{python(b, &.{
                .{ .file = b.path("test/cli/integration.py") },
                .{ .exe = echo },
                .{ .text = b.graph.zig_exe },
                .{ .exe = cli_fixture },
            }, 0)},
        },
        .{
            .step = "test-cfg",
            .description = "Exercise typed config CLI/MCP round-trips over a real daemon",
            .runs = &.{python(b, &.{
                .{ .file = b.path("test/cfg/integration.py") },
                .{ .exe = echo },
            }, 0)},
        },
        .{
            .step = "test-conformance",
            .description = "Run the agent-contract conformance suite against venom-echo",
            .runs = &.{addConformance(b, .{ .suite = suite, .exe = echo, .profile = profile })},
        },
        .{
            .step = "test-conformance-events",
            .description = "Exercise event-only conformance profiles and reject broken streams",
            .runs = &.{
                addConformance(b, .{ .suite = suite, .exe = echo, .profile = events_profile }),
                python(b, &.{
                    .{ .file = b.path("test/conformance/events.py") },
                    .{ .file = suite },
                    .{ .exe = echo },
                    .{ .file = events_profile },
                }, 0),
            },
        },
        .{
            .step = "test-conformance-generation",
            .description = "Check local and remote generation agreement canaries",
            .runs = &.{python(b, &.{
                .{ .file = b.path("test/conformance/generation.py") },
                .{ .file = suite },
            }, 0)},
        },
        // The suite isolates HOME, TMPDIR and every XDG dir, runtime included.
        .{
            .step = "test-conformance-isolation",
            .description = "Check that the conformance suite never reaches the caller's real dirs",
            .runs = &.{python(b, &.{
                .{ .file = b.path("test/conformance/isolation.py") },
                .{ .file = suite },
                .{ .exe = echo },
                .{ .file = profile },
            }, 0)},
        },
        // The suite must fail a profile whose "mutation" is read-only.
        .{
            .step = "test-conformance-canary",
            .description = "Check that the conformance suite fails a nonconforming profile",
            .runs = &.{canary(b, echo, "read-only-mutation.json", "not ok grants")},
        },
        // The suite must check doctor's no-daemon fix and message against the
        // profile; venom-echo keeps the defaults, so an override must fail.
        .{
            .step = "test-conformance-no-daemon",
            .description = "Check that the conformance suite checks the profile's no-daemon " ++
                "doctor values",
            .runs = &.{canary(b, echo, "no-daemon-override.json", "not ok doctor")},
        },
    };
    for (checks) |check| {
        const step = b.step(check.step, check.description);
        for (check.runs) |run| step.dependOn(&run.step);
        test_step.dependOn(step);
    }

    // Leak canary: a test that leaks must fail. This guards the guarantee that
    // `std.testing.allocator` turns leaks into test failures.
    const leak_step = b.step("test-leak-canary", "Check that a leaking test fails");
    const leak = b.addSystemCommand(&.{ b.graph.zig_exe, "test" });
    leak.addFileArg(b.path("test/leak/leak.zig"));
    // Match the leak report specifically (not just any failure); capturing
    // stderr also keeps the expected failure out of the build output.
    leak.expectStdErrMatch("1 tests leaked memory");
    leak.expectExitCode(1);
    leak.has_side_effects = true;
    leak_step.dependOn(&leak.step);
    test_step.dependOn(leak_step);

    // Consumer smoke test: a separate package that depends on venom-std
    // through its build.zig.zon, the same way other venom repos will.
    const consumer_step = b.step("test-consumer", "Build a package that depends on venom-std");
    const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test" });
    consumer.setCwd(b.path("test/consumer"));
    consumer.has_side_effects = true;
    consumer.expectExitCode(0);
    consumer_step.dependOn(&consumer.step);
    test_step.dependOn(consumer_step);
}
