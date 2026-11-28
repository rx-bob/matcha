const std = @import("std");
const c = std.c;

pub const assets = @import("render/assets.zig");
pub const errors = @import("errors.zig");
pub const path = @import("path.zig");
const json_input = @import("json_input.zig");
pub const render_html = @import("render/render_html.zig");
pub const render_toon = @import("render/render_toon.zig");
const plan_read = @import("plan_read.zig");
const serve_options = @import("serve/serve_options.zig");
pub const serve = @import("serve/serve.zig");
pub const loop_options = @import("loop/loop_options.zig");
pub const loop_config = @import("loop/loop_config.zig");
const loop_models = @import("loop/loop_models.zig");
pub const loop_store = @import("loop/loop_store.zig");
const loop_runtime = @import("loop/loop.zig");
pub const loop_backend = @import("loop/loop_backend.zig");
pub const etiquette = @import("etiquette/etiquette.zig");
const etiquette_agy = @import("etiquette/etiquette_agy.zig");
const etiquette_codex = @import("etiquette/etiquette_codex.zig");
const etiquette_droid = @import("etiquette/etiquette_droid.zig");
pub const etiquette_hooks = @import("etiquette/etiquette_hooks.zig");
pub const etiquette_install = @import("etiquette/etiquette_install.zig");

pub const version = "0.1.0";

pub const ExitCode = serve_options.ExitCode;

pub const RenderOptions = struct {
    target: render_html.RenderTarget,
    input: []const u8,
    output: []const u8,
};

pub const RenderOptionsResult = union(enum) {
    ok: RenderOptions,
    err: errors.CliError,
};

pub fn run(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const args = if (argv.len > 0) argv[1..] else argv;
    std.debug.assert(args.len <= argv.len);
    std.debug.assert(args.len + @min(argv.len, 1) == argv.len);

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    const exit_code = runArgsRuntime(
        init.gpa,
        args,
        init.io,
        stdout,
        stderr,
        null,
        init.environ_map,
        null,
    ) catch |err| blk: {
        try stderr.print("Internal error: {s}\n", .{@errorName(err)});
        break :blk ExitCode.failure;
    };
    try stdout.flush();
    try stderr.flush();

    if (exit_code != .ok) {
        std.process.exit(@backingInt(exit_code));
    }
}

pub fn runArgs(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    if (std.c.getenv("PATH")) |path_value| {
        const path_text = std.mem.span(path_value);
        std.debug.assert(path_text.len <= std.math.maxInt(u32));
        try environment.put("PATH", path_text);
    }
    return runArgsRuntime(allocator, args, io, stdout, stderr, null, &environment, null);
}

pub const RuntimeInputs = struct {
    stdin_bytes: ?[]const u8 = null,
    etiquette_state_root: ?[]const u8 = null,
    etiquette_config_path: ?[]const u8 = null,
    install_matcha_exe: ?[]const u8 = null,
    install_cwd: ?[]const u8 = null,
    install_git_program: ?[]const u8 = null,
};

pub fn runArgsRuntime(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    std.debug.assert(store_root == null or store_root.?.len > 0);
    return runArgsRuntimeWithInputs(
        allocator,
        args,
        io,
        stdout,
        stderr,
        store_root,
        parent_environment,
        runner_override,
        null,
    );
}

pub fn runArgsRuntimeWithInputs(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
    runtime_inputs: ?RuntimeInputs,
) !ExitCode {
    const command = if (args.len > 0) args[0] else "";
    std.debug.assert(args.len == 0 or command.len == args[0].len);
    std.debug.assert(args.len <= std.math.maxInt(u32));

    if (try runEarlyCommand(command, stdout)) |exit_code| return exit_code;
    if (try dispatchCommand(
        allocator,
        command,
        args,
        io,
        stdout,
        stderr,
        store_root,
        parent_environment,
        runner_override,
        runtime_inputs,
    )) |exit_code| return exit_code;

    try writeHelp(stdout);
    try stdout.writeByte('\n');
    try stderr.print("Unknown command: {s}\n", .{command});
    return .usage;
}

fn runEarlyCommand(command: []const u8, stdout: *std.Io.Writer) !?ExitCode {
    std.debug.assert(command.len <= std.math.maxInt(u32));
    if (isHelpCommand(command)) {
        try writeHelp(stdout);
        return .ok;
    }
    if (isVersionCommand(command)) {
        try writeVersion(stdout);
        return .ok;
    }
    if (std.mem.eql(u8, command, "usage")) {
        try writeUsageGuide(stdout);
        return .ok;
    }
    std.debug.assert(!isHelpCommand(command));
    return null;
}

fn dispatchCommand(
    allocator: std.mem.Allocator,
    command: []const u8,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
    runtime_inputs: ?RuntimeInputs,
) !?ExitCode {
    std.debug.assert(args.len == 0 or command.ptr == args[0].ptr);
    std.debug.assert(args.len <= std.math.maxInt(u32));
    std.debug.assert(command.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, command, "etiquette")) {
        return try runEtiquetteCommand(
            allocator,
            io,
            args[1..],
            stdout,
            stderr,
            parent_environment,
            runtime_inputs,
        );
    }

    if (std.mem.eql(u8, command, "plan")) {
        if (args.len > 1 and std.mem.eql(u8, args[1], "read")) {
            return try runPlanReadCommand(allocator, io, args[2..], stdout, stderr);
        }
        return try runRenderCommand(allocator, .plan, io, args[1..], stdout, stderr);
    }

    if (std.mem.eql(u8, command, "map")) {
        return try runRenderCommand(allocator, .map, io, args[1..], stdout, stderr);
    }

    if (std.mem.eql(u8, command, "serve")) {
        return try runServeCommand(allocator, io, args[1..], stdout, stderr);
    }

    if (std.mem.eql(u8, command, "loop")) {
        return try runLoopCommand(
            allocator,
            io,
            args[1..],
            stdout,
            stderr,
            store_root,
            parent_environment,
            runner_override,
        );
    }

    return null;
}

fn runEtiquetteCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runtime_inputs: ?RuntimeInputs,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    if (args.len == 0 or isHelpCommand(args[0])) {
        try writeEtiquetteUsage(stdout);
        return .ok;
    }
    std.debug.assert(args.len > 0);
    if (std.mem.eql(u8, args[0], "enable")) {
        return runEtiquetteTargetCommand(
            allocator,
            .enable,
            io,
            args[1..],
            stdout,
            stderr,
            parent_environment,
            runtime_inputs,
        );
    }
    if (std.mem.eql(u8, args[0], "disable")) {
        return runEtiquetteTargetCommand(
            allocator,
            .disable,
            io,
            args[1..],
            stdout,
            stderr,
            parent_environment,
            runtime_inputs,
        );
    }
    if (std.mem.eql(u8, args[0], "hook")) {
        return runEtiquetteHookCommand(
            allocator,
            args,
            io,
            stdout,
            stderr,
            parent_environment,
            runtime_inputs,
        );
    }
    try stderr.print("Unknown etiquette command: {s}\n", .{args[0]});
    try writeEtiquetteUsage(stderr);
    return .usage;
}

fn runEtiquetteHookCommand(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runtime_inputs: ?RuntimeInputs,
) !ExitCode {
    std.debug.assert(args.len > 0);
    std.debug.assert(std.mem.eql(u8, args[0], "hook"));
    std.debug.assert(args.len <= std.math.maxInt(u32));

    if (args.len == 2) {
        if (std.mem.eql(u8, args[1], "codex")) {
            return runEtiquetteHookAdapter(
                allocator,
                .codex,
                null,
                io,
                stdout,
                stderr,
                parent_environment,
                runtime_inputs,
            );
        }
        if (std.mem.eql(u8, args[1], "droid")) {
            return runEtiquetteHookAdapter(
                allocator,
                .droid,
                null,
                io,
                stdout,
                stderr,
                parent_environment,
                runtime_inputs,
            );
        }
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "agy")) {
        if (etiquette_agy.kindFromCommandName(args[2])) |kind| {
            return runEtiquetteHookAdapter(
                allocator,
                .agy,
                kind,
                io,
                stdout,
                stderr,
                parent_environment,
                runtime_inputs,
            );
        }
    }
    try stderr.writeAll("Unknown etiquette hook adapter.\n");
    try writeEtiquetteUsage(stderr);
    return .usage;
}

const EtiquetteAction = enum {
    enable,
    disable,

    fn name(self: EtiquetteAction) []const u8 {
        std.debug.assert(@tagName(self).len > 0);
        return @tagName(self);
    }
};

fn runEtiquetteTargetCommand(
    allocator: std.mem.Allocator,
    action: EtiquetteAction,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runtime_inputs: ?RuntimeInputs,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    for (args) |arg| {
        if (isHelpCommand(arg)) {
            try writeEtiquetteUsage(stdout);
            return .ok;
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const session_allocator = arena.allocator();

    var target_buffer: [4]etiquette_install.Target = undefined;
    var target_count = (try parseEtiquetteTargets(action, args, stderr, &target_buffer)) orelse
        return .usage;
    std.debug.assert(target_count <= target_buffer.len);
    if (target_count == 0) {
        target_count = (try installedEtiquetteTargets(
            session_allocator,
            io,
            action,
            stderr,
            parent_environment,
            &target_buffer,
        )) orelse return .usage;
    }
    std.debug.assert(target_count > 0);

    return applyEtiquetteAction(
        session_allocator,
        action,
        io,
        etiquetteInstallInputs(parent_environment, runtime_inputs),
        target_buffer[0..target_count],
        stdout,
        stderr,
    );
}

fn parseEtiquetteTargets(
    action: EtiquetteAction,
    args: []const []const u8,
    stderr: *std.Io.Writer,
    target_buffer: *[4]etiquette_install.Target,
) !?usize {
    std.debug.assert(target_buffer.len > 0);
    var target_count: usize = 0;
    for (args) |name| {
        const target = etiquette_install.targetFromName(name) orelse {
            try stderr.print("Unknown etiquette {s} harness: {s}\n", .{ action.name(), name });
            try writeEtiquetteUsage(stderr);
            return null;
        };
        if (std.mem.indexOfScalar(
            etiquette_install.Target,
            target_buffer[0..target_count],
            target,
        ) != null) continue;
        if (target_count == target_buffer.len) {
            try stderr.print("Too many etiquette {s} harnesses.\n", .{action.name()});
            try writeEtiquetteUsage(stderr);
            return null;
        }
        target_buffer[target_count] = target;
        target_count += 1;
        std.debug.assert(target_count <= target_buffer.len);
    }
    std.debug.assert(target_count <= target_buffer.len);
    return target_count;
}

fn installedEtiquetteTargets(
    session_allocator: std.mem.Allocator,
    io: std.Io,
    action: EtiquetteAction,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    target_buffer: *[4]etiquette_install.Target,
) !?usize {
    std.debug.assert(target_buffer.len > 0);
    const installed = try etiquette_install.installedTargetsAlloc(
        session_allocator,
        io,
        parent_environment,
    );
    if (installed.len == 0) {
        try stderr.print(
            "No installed supported harnesses found. " ++
                "Pass a harness explicitly, for example: matcha etiquette {s} codex\n",
            .{action.name()},
        );
        try writeEtiquetteUsage(stderr);
        return null;
    }
    if (installed.len > target_buffer.len) {
        try stderr.writeAll("Too many installed etiquette harnesses.\n");
        return null;
    }
    @memcpy(target_buffer[0..installed.len], installed);
    std.debug.assert(installed.len <= target_buffer.len);
    return installed.len;
}

fn etiquetteInstallInputs(
    parent_environment: *const std.process.Environ.Map,
    runtime_inputs: ?RuntimeInputs,
) etiquette_install.InstallInputs {
    const inputs: etiquette_install.InstallInputs = .{
        .environment = parent_environment,
        .matcha_exe_path = if (runtime_inputs) |runtime| runtime.install_matcha_exe else null,
        .cwd = if (runtime_inputs) |runtime| runtime.install_cwd else null,
        .git_program = if (runtime_inputs) |runtime|
            runtime.install_git_program orelse "git"
        else
            "git",
    };
    std.debug.assert(inputs.git_program.len > 0);
    std.debug.assert(inputs.environment == parent_environment);
    return inputs;
}

fn applyEtiquetteAction(
    session_allocator: std.mem.Allocator,
    action: EtiquetteAction,
    io: std.Io,
    inputs: etiquette_install.InstallInputs,
    targets: []const etiquette_install.Target,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(targets.len > 0);
    std.debug.assert(targets.len <= std.math.maxInt(u32));
    switch (action) {
        .enable => etiquette_install.enable(
            session_allocator,
            io,
            inputs,
            targets,
            stdout,
            stderr,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .failure,
        },
        .disable => etiquette_install.disable(
            session_allocator,
            io,
            inputs,
            targets,
            stdout,
            stderr,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .failure,
        },
    }
    return .ok;
}

const EtiquetteHookAdapter = enum { codex, droid, agy };

fn runEtiquetteHookAdapter(
    allocator: std.mem.Allocator,
    adapter: EtiquetteHookAdapter,
    kind: ?etiquette_agy.EventKind,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runtime_inputs: ?RuntimeInputs,
) !ExitCode {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const session_allocator = arena.allocator();

    const input = if (runtime_inputs) |inputs|
        inputs.stdin_bytes orelse try readHookInput(io, session_allocator, stderr)
    else
        try readHookInput(io, session_allocator, stderr);
    std.debug.assert(adapter == .agy or kind == null);
    std.debug.assert(input.len <= etiquette_hooks.max_event_bytes);

    var interval_context = HookIntervalContext{
        .allocator = session_allocator,
        .io = io,
        .stderr = stderr,
        .config_path = if (runtime_inputs) |inputs| inputs.etiquette_config_path else null,
    };
    const options: etiquette_hooks.HandleOptions = .{
        .state_root = if (runtime_inputs) |inputs| inputs.etiquette_state_root else null,
        .startup_interval = .{
            .context = &interval_context,
            .getFn = HookIntervalContext.get,
        },
    };
    switch (adapter) {
        .codex => try etiquette_codex.handle(
            session_allocator,
            io,
            parent_environment,
            options,
            input,
            stdout,
            stderr,
        ),
        .droid => try etiquette_droid.handle(
            session_allocator,
            io,
            parent_environment,
            options,
            input,
            stdout,
            stderr,
        ),
        .agy => try etiquette_agy.handle(
            session_allocator,
            io,
            parent_environment,
            options,
            kind orelse .unknown,
            input,
            stdout,
            stderr,
        ),
    }
    return .ok;
}

const HookIntervalContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stderr: *std.Io.Writer,
    config_path: ?[]const u8,

    fn get(context: *anyopaque) anyerror!u32 {
        const self: *HookIntervalContext = @ptrCast(@alignCast(context));
        const interval = self.load() catch |err| {
            try self.stderr.print(
                "Etiquette hook: cannot read reminder interval: {s}; using {d}.\n",
                .{
                    @errorName(err),
                    etiquette.default_reminder_every,
                },
            );
            std.debug.assert(etiquette.default_reminder_every > 0);
            return etiquette.default_reminder_every;
        };
        std.debug.assert(interval > 0);
        return interval;
    }

    fn load(self: *HookIntervalContext) !u32 {
        std.debug.assert(self.config_path == null or self.config_path.?.len > 0);
        if (self.config_path) |config_path| {
            std.debug.assert(config_path.len > 0);
            return loop_config.loadEtiquetteReminderEveryAtPath(
                self.allocator,
                self.io,
                config_path,
                self.stderr,
            );
        }
        return loop_config.loadEtiquetteReminderEvery(self.allocator, self.io, self.stderr);
    }
};

fn readHookInput(io: std.Io, allocator: std.mem.Allocator, stderr: *std.Io.Writer) ![]const u8 {
    std.debug.assert(etiquette_hooks.max_event_bytes > 0);
    var buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &buffer);
    const input = reader.interface.allocRemaining(
        allocator,
        .limited(etiquette_hooks.max_event_bytes),
    ) catch |err| {
        try stderr.print(
            "Cannot read hook stdin (maximum 1 MiB): {s}\n",
            .{@errorName(err)},
        );
        return "";
    };
    std.debug.assert(input.len <= etiquette_hooks.max_event_bytes);
    return input;
}

fn writeEtiquetteUsage(writer: *std.Io.Writer) !void {
    const usage =
        \\Usage: matcha etiquette enable [codex|droid|agy]
        \\       matcha etiquette disable [codex|droid|agy]
        \\       matcha etiquette hook codex
        \\       matcha etiquette hook droid
        \\       matcha etiquette hook agy session-start
        \\       matcha etiquette hook agy pre-invocation
        \\
        \\Enables or disables user-level hooks and the etiquette/ Git user-level ignore rule.
        \\Without a harness name, enable and disable select supported harnesses already present.
        \\Codex hooks require native trust activation through /hooks after registration.
        \\Droid hooks reload when their user settings change; review them in /hooks.
        \\agy reads named hook groups from ~/.gemini/config/hooks.json; review them in /hooks.
        \\
        \\Reads one native hook event from stdin and emits its JSON response.
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, usage, "\n"));
    try writer.writeAll(usage);
}

fn runLoopCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    return runLoopCommandWithInputs(
        allocator,
        io,
        args,
        stdout,
        stderr,
        store_root,
        parent_environment,
        runner_override,
        null,
    );
}

pub const LoopInputs = struct {
    user_path: ?[]const u8 = null,
    project_path: []const u8,
    stdin_bytes: []const u8 = "",
};

pub fn runLoopCommandWithInputs(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
    inputs: ?LoopInputs,
) !ExitCode {
    std.debug.assert(inputs == null or inputs.?.project_path.len > 0);
    const command = switch (loop_options.parseLoopCommand(allocator, args, true, "")) {
        .ok => |parsed| parsed,
        .err => |cli_error| {
            try writeCliError(stderr, cli_error);
            try writeLoopUsage(stderr);
            return .usage;
        },
    };
    defer switch (command) {
        .run => |run_options| loop_options.deinitParsedRun(allocator, run_options),
        .@"resume" => |resume_options| loop_options.deinitParsedResume(allocator, resume_options),
        else => {},
    };
    switch (command) {
        .config => return runLoopConfig(allocator, io, stdout, stderr),
        .help => {
            try writeLoopHelp(stdout);
            return .ok;
        },
        else => {},
    }

    var store = loop_store.Store.init(allocator, io, store_root) catch |err| {
        try stderr.print("Cannot initialize loop store: {s}\n", .{@errorName(err)});
        return .failure;
    };
    defer store.deinit(allocator);
    std.debug.assert(store.root.len > 0);

    return dispatchLoopCommand(
        allocator,
        io,
        &store,
        command,
        inputs,
        stdout,
        stderr,
        parent_environment,
        runner_override,
    );
}

fn dispatchLoopCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *loop_store.Store,
    command: loop_options.LoopCommand,
    inputs: ?LoopInputs,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
) !ExitCode {
    std.debug.assert(command != .config and command != .help);
    std.debug.assert(store.root.len > 0);
    switch (command) {
        .run => |run_options| return runLoopRunCommand(
            allocator,
            io,
            store,
            run_options,
            inputs,
            stdout,
            stderr,
            parent_environment,
            runner_override,
        ),
        .@"resume" => |resume_options| return runLoopResumeCommand(
            allocator,
            io,
            store,
            resume_options,
            stdout,
            stderr,
            parent_environment,
            runner_override,
        ),
        .list => return writeLoopList(allocator, store, stdout, stderr),
        .show => |options| {
            const id = (try requireLoopId(options.id, io, stderr)) orelse return .usage;
            return writeLoopShow(allocator, store, id, stdout, stderr);
        },
        .update => |options| {
            const id = (try requireLoopId(options.id, io, stderr)) orelse return .usage;
            return updateLoop(allocator, store, id, options, stdout, stderr);
        },
        .verify => |options| {
            const id = (try requireLoopId(options.id, io, stderr)) orelse return .usage;
            return verifyLoop(allocator, store, id, options, stdout, stderr);
        },
        .config, .help => unreachable,
    }
}

fn requireLoopId(
    explicit_id: ?[]const u8,
    io: std.Io,
    stderr: *std.Io.Writer,
) !?[]const u8 {
    std.debug.assert(explicit_id == null or explicit_id.?.len <= std.math.maxInt(u32));
    const id = resolveLoopId(explicit_id, io) orelse {
        try stderr.writeAll("Loop ID required; pass <id> or set MATCHA_LOOP_ID\n");
        return null;
    };
    std.debug.assert(explicit_id != null or id.len > 0);
    return id;
}

fn loopServices(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *loop_store.Store,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runner: loop_backend.BackendRunner,
) loop_runtime.Services {
    const services: loop_runtime.Services = .{
        .allocator = allocator,
        .io = io,
        .store = store,
        .parent_environment = parent_environment,
        .runner = runner,
        .stdout = stdout,
        .stderr = stderr,
    };
    std.debug.assert(services.store == store);
    std.debug.assert(services.stdout == stdout);
    std.debug.assert(services.stderr == stderr);
    return services;
}

fn runLoopRunCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *loop_store.Store,
    cli: loop_options.RunOptions,
    inputs: ?LoopInputs,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
) !ExitCode {
    std.debug.assert(inputs == null or inputs.?.project_path.len > 0);
    const user_path = if (inputs == null)
        try loop_config.configPathAlloc(allocator)
    else
        null;
    defer if (user_path) |v| allocator.free(v);
    const user_path_arg = if (inputs) |v| v.user_path else user_path;
    const project_path_arg = cli.config_path orelse
        (if (inputs) |v| v.project_path else ".matcha.json");
    var resolved = loop_config.resolve(
        allocator,
        io,
        cli,
        user_path_arg,
        project_path_arg,
        stderr,
    ) catch return .failure;
    defer resolved.deinit();
    var effective_options = resolved.run;
    const prompt_code = try resolveLoopPrompt(
        resolved.arena.allocator(),
        io,
        cli,
        &effective_options,
        inputs,
        stderr,
    );
    if (prompt_code != .ok) return prompt_code;
    std.debug.assert(effective_options.prompt.len > 0);
    var real_runner: loop_backend.RealBackendRunner = .{};
    return switch (try loop_runtime.run(
        loopServices(
            allocator,
            io,
            store,
            stdout,
            stderr,
            parent_environment,
            runner_override orelse real_runner.runner(),
        ),
        effective_options,
    )) {
        .ok => .ok,
        .failure => .failure,
    };
}

fn resolveLoopPrompt(
    session_allocator: std.mem.Allocator,
    io: std.Io,
    cli: loop_options.RunOptions,
    options: *loop_options.RunOptions,
    inputs: ?LoopInputs,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(cli.prompt.len == options.prompt.len);
    const wants_stdin = !cli.prompt_explicit and
        cli.prompt_file == null and
        (inputs != null or !(std.Io.File.stdin().isTty(io) catch true));
    if (wants_stdin) {
        var buffer: [4096]u8 = undefined;
        var reader = std.Io.File.stdin().reader(io, &buffer);
        const bytes = if (inputs) |v|
            v.stdin_bytes
        else
            reader.interface.allocRemaining(
                session_allocator,
                .limited(1024 * 1024),
            ) catch |err| {
                try stderr.print(
                    "Cannot read prompt stdin (maximum 1 MiB): {s}\n",
                    .{@errorName(err)},
                );
                return .failure;
            };
        if (std.mem.trim(u8, bytes, " \t\r\n").len != 0) options.prompt = bytes;
    }
    if (!cli.prompt_explicit and options.prompt.len == 0) {
        if (options.prompt_file) |prompt_path| {
            options.prompt = std.Io.Dir.cwd().readFileAlloc(
                io,
                prompt_path,
                session_allocator,
                .limited(1024 * 1024),
            ) catch |err| {
                try stderr.print(
                    "Cannot read prompt file {s} (maximum 1 MiB): {s}\n",
                    .{ prompt_path, @errorName(err) },
                );
                return .failure;
            };
        }
    }
    if (std.mem.trim(u8, options.prompt, " \t\r\n").len == 0) {
        try writeCliError(stderr, .missing_prompt);
        return .usage;
    }
    std.debug.assert(options.prompt.len > 0);
    std.debug.assert(options.prompt.len <= std.math.maxInt(u32));
    return .ok;
}

fn runLoopResumeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *loop_store.Store,
    resume_options: loop_options.ResumeOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
) !ExitCode {
    var id: ?[]const u8 = resume_options.id;
    var owned_id: ?[]const u8 = null;
    defer if (owned_id) |value| allocator.free(value);
    if (resume_options.last) {
        owned_id = try store.resolveLatestLoopId(allocator);
        id = owned_id;
    }
    std.debug.assert(resume_options.last == false or owned_id != null);
    const resolved_id = id orelse {
        try stderr.writeAll(
            "No loop to resume; create one with matcha loop or pass an id.\n",
        );
        return .usage;
    };
    std.debug.assert(id == null or id.?.len <= std.math.maxInt(u32));
    var real_runner: loop_backend.RealBackendRunner = .{};
    return switch (loop_runtime.resumeLoopWithOptions(
        loopServices(
            allocator,
            io,
            store,
            stdout,
            stderr,
            parent_environment,
            runner_override orelse real_runner.runner(),
        ),
        resolved_id,
        resume_options,
    ) catch |err| {
        if (err == error.LoopCannotResume) {
            try stderr.print(
                "Cannot resume loop {s} from its current status\n",
                .{resolved_id},
            );
            return .failure;
        }
        if (err == error.FileNotFound or err == error.NotDir) {
            return reportLoopStoreError(err, resolved_id, stderr);
        }
        return err;
    }) {
        .ok => .ok,
        .failure => .failure,
    };
}

pub const ConfigSelector = struct {
    context: *anyopaque,
    selectFn: *const fn (
        context: *anyopaque,
        stdout: *std.Io.Writer,
        title: []const u8,
        choices: []const []const u8,
        initial: usize,
    ) anyerror!usize,

    fn select(
        self: ConfigSelector,
        stdout: *std.Io.Writer,
        title: []const u8,
        choices: []const []const u8,
        initial: usize,
    ) !usize {
        std.debug.assert(choices.len > 0);
        return self.selectFn(self.context, stdout, title, choices, initial);
    }
};

const RealConfigSelector = struct {
    fn selectFn(
        _: *anyopaque,
        stdout: *std.Io.Writer,
        title: []const u8,
        choices: []const []const u8,
        initial: usize,
    ) anyerror!usize {
        std.debug.assert(choices.len > 0);
        return selectConfigOption(stdout, title, choices, initial);
    }
};

fn realConfigSelector() ConfigSelector {
    return .{ .context = undefined, .selectFn = RealConfigSelector.selectFn };
}

fn runLoopConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    var input = stdinDirectoryAcquirer(io);
    return runLoopConfigWith(
        allocator,
        io,
        stdout,
        stderr,
        input.acquirer(),
        realConfigSelector(),
        null,
    );
}

pub fn runLoopConfigWith(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    selector: ConfigSelector,
    config_path: ?[]const u8,
) !ExitCode {
    const effective_path = if (config_path) |p|
        try allocator.dupe(u8, p)
    else
        try loop_config.configPathAlloc(allocator);
    defer allocator.free(effective_path);
    std.debug.assert(effective_path.len > 0);

    var config: loop_config.Config = .{};
    defer if (config.model) |model| allocator.free(model);
    if (!try loadLoopConfigForEdit(allocator, io, effective_path, stderr, &config)) {
        return .failure;
    }

    if (!acquirer.isInteractive()) {
        try stderr.writeAll("matcha loop config requires an interactive terminal.\n");
        return .usage;
    }

    const discovery_binary = try chooseLoopBackend(
        allocator,
        io,
        effective_path,
        &config,
        stdout,
        selector,
    );
    defer if (discovery_binary) |v| allocator.free(v);

    const model_code = try chooseConfigModelFromCatalog(
        allocator,
        io,
        stdout,
        stderr,
        acquirer,
        selector,
        &config,
        discovery_binary,
    );
    if (model_code != .ok) return model_code;

    const limits_code = try promptConfigLimits(
        allocator,
        stdout,
        stderr,
        acquirer,
        selector,
        &config,
    );
    if (limits_code != .ok) return limits_code;

    std.debug.assert(config.max_turns == null or config.max_turns.? > 0);
    std.debug.assert(config.etiquette_reminder_every > 0);
    std.debug.assert(config.schema_version >= 1);
    return saveLoopConfig(allocator, io, effective_path, config, stdout, stderr);
}

fn promptConfigLimits(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    selector: ConfigSelector,
    config: *loop_config.Config,
) !ExitCode {
    const turns_code = try promptConfigMaxTurns(
        allocator,
        stdout,
        stderr,
        acquirer,
        selector,
        config,
    );
    if (turns_code != .ok) return turns_code;
    const interval_code = try promptConfigEtiquetteInterval(
        allocator,
        stdout,
        stderr,
        acquirer,
        config,
    );
    if (interval_code != .ok) return interval_code;
    std.debug.assert(config.max_turns == null or config.max_turns.? > 0);
    std.debug.assert(config.etiquette_reminder_every > 0);
    return .ok;
}

fn loadLoopConfigForEdit(
    allocator: std.mem.Allocator,
    io: std.Io,
    effective_path: []const u8,
    stderr: *std.Io.Writer,
    config: *loop_config.Config,
) !bool {
    std.debug.assert(effective_path.len > 0);
    var parsed: ?std.json.Parsed(loop_config.Config) = loop_config.loadAtPathWithDiagnostic(
        allocator,
        io,
        effective_path,
        stderr,
    ) catch return false;
    defer if (parsed) |*value| value.deinit();
    if (parsed) |*value| {
        config.* = value.value;
        if (config.model) |model| {
            config.model = null;
            config.model = try allocator.dupe(u8, model);
            std.debug.assert(config.model.?.len == model.len);
        }
    }
    std.debug.assert(config.max_turns == null or config.max_turns.? > 0);
    std.debug.assert(config.etiquette_reminder_every > 0);
    std.debug.assert(config.schema_version >= 1);
    return true;
}

fn chooseLoopBackend(
    allocator: std.mem.Allocator,
    io: std.Io,
    effective_path: []const u8,
    config: *loop_config.Config,
    stdout: *std.Io.Writer,
    selector: ConfigSelector,
) !?[]const u8 {
    std.debug.assert(effective_path.len > 0);
    const backend_choices = [_][]const u8{ "codex", "droid", "agy" };
    const backend_index: usize = switch (config.backend) {
        .codex => 0,
        .droid => 1,
        .agy => 2,
    };
    std.debug.assert(backend_index < backend_choices.len);
    const previous_backend = config.backend;
    config.backend = switch (try selector.select(
        stdout,
        "Default harness",
        &backend_choices,
        backend_index,
    )) {
        0 => .codex,
        1 => .droid,
        2 => .agy,
        else => unreachable,
    };
    if (config.backend != previous_backend) {
        if (config.model) |old_model| allocator.free(old_model);
        config.model = null;
        return null;
    }
    const backend_bin = config.backend_bin orelse return null;
    const config_dir = std.fs.path.dirname(effective_path) orelse ".";
    std.debug.assert(config_dir.len > 0);
    std.debug.assert(config_dir.len <= effective_path.len);
    const resolved = try loop_config.resolveExecutablePath(
        allocator,
        io,
        config_dir,
        backend_bin,
    );
    std.debug.assert(resolved.len > 0);
    return resolved;
}

fn buildConfigModelChoices(
    allocator: std.mem.Allocator,
    models: []const loop_models.Model,
    config: *const loop_config.Config,
    model_choices: *std.ArrayList(ConfigModelChoice),
) !usize {
    try model_choices.append(allocator, .{
        .id = null,
        .label = "Harness default (no model override)",
    });
    var selected_model: usize = 0;
    var has_saved_model = false;
    for (models) |model| {
        std.debug.assert(model.id.len > 0);
        std.debug.assert(model.name.len > 0);
        const label = try std.fmt.allocPrint(allocator, "{s} [{s}]", .{ model.name, model.id });
        errdefer allocator.free(label);
        const index = model_choices.items.len;
        try model_choices.append(allocator, .{
            .id = model.id,
            .label = label,
            .owns_label = true,
        });
        std.debug.assert(model_choices.items.len == index + 1);
        if (config.model) |saved| if (std.mem.eql(u8, saved, model.id)) {
            selected_model = index;
            has_saved_model = true;
        };
    }
    if (config.model) |saved| {
        if (!has_saved_model) {
            const label = try std.fmt.allocPrint(allocator, "Saved model [{s}]", .{saved});
            errdefer allocator.free(label);
            selected_model = model_choices.items.len;
            try model_choices.append(allocator, .{
                .id = saved,
                .label = label,
                .owns_label = true,
            });
        }
    }
    std.debug.assert(selected_model < model_choices.items.len);
    return selected_model;
}

fn chooseConfigModelFromCatalog(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    selector: ConfigSelector,
    config: *loop_config.Config,
    discovery_binary: ?[]const u8,
) !ExitCode {
    std.debug.assert(discovery_binary == null or discovery_binary.?.len > 0);
    var catalog = try loop_models.load(allocator, io, config.backend, discovery_binary);
    defer catalog.deinit(allocator);
    std.debug.assert(catalog.items.items.len <= catalog.items.capacity);
    var model_choices: std.ArrayList(ConfigModelChoice) = .empty;
    defer {
        for (model_choices.items) |choice| if (choice.owns_label) allocator.free(choice.label);
        model_choices.deinit(allocator);
    }
    const selected_model = try buildConfigModelChoices(
        allocator,
        catalog.items.items,
        config,
        &model_choices,
    );
    std.debug.assert(selected_model < model_choices.items.len);
    return chooseConfigModel(
        allocator,
        stdout,
        stderr,
        acquirer,
        selector,
        config,
        &model_choices,
        selected_model,
    );
}

fn chooseConfigModel(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    selector: ConfigSelector,
    config: *loop_config.Config,
    model_choices: *std.ArrayList(ConfigModelChoice),
    selected_model: usize,
) !ExitCode {
    std.debug.assert(selected_model < model_choices.items.len);
    const custom_model_choice = model_choices.items.len;
    try model_choices.append(allocator, .{
        .id = null,
        .label = "Enter a custom model ID",
        .custom = true,
    });
    std.debug.assert(custom_model_choice < model_choices.items.len);
    const model_labels = try allocator.alloc([]const u8, model_choices.items.len);
    defer allocator.free(model_labels);
    for (model_choices.items, 0..) |choice, index| model_labels[index] = choice.label;
    std.debug.assert(model_labels.len == model_choices.items.len);
    const selected_choice = try selector.select(
        stdout,
        "Default model",
        model_labels,
        selected_model,
    );
    std.debug.assert(selected_choice <= custom_model_choice);
    if (selected_choice == custom_model_choice) {
        try stdout.writeAll("Model ID: ");
        try stdout.flush();
        const model_line = try readConfigLine(allocator, acquirer, stderr);
        defer allocator.free(model_line);
        const model_value = std.mem.trim(u8, model_line, " \t\r\n");
        if (model_value.len == 0) {
            try stderr.writeAll("Model ID cannot be empty.\n");
            return .usage;
        }
        const owned_model = try allocator.dupe(u8, model_value);
        if (config.model) |old_model| allocator.free(old_model);
        config.model = owned_model;
        std.debug.assert(config.model.?.len == model_value.len);
        return .ok;
    }
    if (model_choices.items[selected_choice].id) |selected_id| {
        const owned_model = try allocator.dupe(u8, selected_id);
        if (config.model) |old_model| allocator.free(old_model);
        config.model = owned_model;
        std.debug.assert(config.model.?.len == selected_id.len);
        return .ok;
    }
    if (config.model) |old_model| allocator.free(old_model);
    config.model = null;
    std.debug.assert(config.model == null);
    return .ok;
}

fn promptConfigMaxTurns(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    selector: ConfigSelector,
    config: *loop_config.Config,
) !ExitCode {
    const turn_choices = [_][]const u8{ "unlimited", "set a maximum" };
    std.debug.assert(turn_choices.len == 2);
    const turn_selection = try selector.select(
        stdout,
        "Turn limit",
        &turn_choices,
        if (config.max_turns == null) 0 else 1,
    );
    std.debug.assert(turn_selection <= 1);
    if (turn_selection == 0) {
        config.max_turns = null;
        std.debug.assert(config.max_turns == null);
        return .ok;
    }
    try stdout.print("Maximum turns (current: {d}): ", .{config.max_turns orelse 10});
    try stdout.flush();
    const turns_line = try readConfigLine(allocator, acquirer, stderr);
    defer allocator.free(turns_line);
    const turns_value = std.mem.trim(u8, turns_line, " \t\r\n");
    const parsed = std.fmt.parseInt(u32, turns_value, 10) catch {
        try stderr.writeAll("Maximum turns must be a positive integer.\n");
        return .usage;
    };
    std.debug.assert(turns_value.len <= turns_line.len);
    if (parsed == 0) {
        try stderr.writeAll("Maximum turns must be a positive integer.\n");
        return .usage;
    }
    std.debug.assert(parsed > 0);
    config.max_turns = parsed;
    std.debug.assert(config.max_turns.? == parsed);
    return .ok;
}

fn promptConfigEtiquetteInterval(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    config: *loop_config.Config,
) !ExitCode {
    try stdout.print(
        "Etiquette reminder interval (every N worker submissions, current: {d}): ",
        .{config.etiquette_reminder_every},
    );
    try stdout.flush();
    const etiquette_line = try readConfigLine(allocator, acquirer, stderr);
    defer allocator.free(etiquette_line);
    const etiquette_value = std.mem.trim(u8, etiquette_line, " \t\r\n");
    const parsed = std.fmt.parseInt(u32, etiquette_value, 10) catch {
        try stderr.writeAll("Etiquette reminder interval must be a positive integer.\n");
        return .usage;
    };
    std.debug.assert(etiquette_value.len <= etiquette_line.len);
    if (parsed == 0) {
        try stderr.writeAll("Etiquette reminder interval must be a positive integer.\n");
        return .usage;
    }
    std.debug.assert(parsed > 0);
    config.etiquette_reminder_every = parsed;
    std.debug.assert(config.etiquette_reminder_every == parsed);
    return .ok;
}

fn saveLoopConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    effective_path: []const u8,
    config: loop_config.Config,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(effective_path.len > 0);
    std.debug.assert(config.etiquette_reminder_every > 0);
    const saved_path = loop_config.saveAtPath(
        allocator,
        io,
        try allocator.dupe(u8, effective_path),
        config,
    ) catch |err| {
        try stderr.print("Cannot save matcha loop config: {s}\n", .{@errorName(err)});
        return .failure;
    };
    defer allocator.free(saved_path);
    std.debug.assert(saved_path.len > 0);
    try stdout.print("Saved matcha loop defaults to {s}\n", .{saved_path});
    return .ok;
}

fn selectConfigOption(
    stdout: *std.Io.Writer,
    title: []const u8,
    choices: []const []const u8,
    initial: usize,
) !usize {
    std.debug.assert(choices.len > 0);
    std.debug.assert(title.len <= std.math.maxInt(u32));
    var original: c.termios = undefined;
    if (c.tcgetattr(c.STDIN_FILENO, &original) != 0) return error.TerminalSetupFailed;
    var raw = original;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.cc[@backingInt(c.V.MIN)] = 1;
    raw.cc[@backingInt(c.V.TIME)] = 0;
    if (c.tcsetattr(c.STDIN_FILENO, .NOW, &raw) != 0) return error.TerminalSetupFailed;
    defer _ = c.tcsetattr(c.STDIN_FILENO, .NOW, &original);

    var selected = @min(initial, choices.len - 1);
    std.debug.assert(selected < choices.len);
    var first_visible = visibleMenuStart(selected, choices.len);
    try drawConfigMenu(stdout, title, choices, selected, first_visible, false);
    while (true) {
        var byte: u8 = 0;
        if (c.read(c.STDIN_FILENO, (&byte)[0..1], 1) != 1) return error.TerminalReadFailed;
        if (byte == '\r' or byte == '\n') {
            try stdout.writeByte('\n');
            try stdout.flush();
            return selected;
        }
        if (byte == 3) return error.ConfigCancelled;
        var changed = false;
        if (byte == 0x1b) {
            var poll_fd = c.pollfd{ .fd = c.STDIN_FILENO, .events = c.POLL.IN, .revents = 0 };
            if (c.poll((&poll_fd)[0..1], 1, 80) > 0 and (poll_fd.revents & c.POLL.IN) != 0) {
                var sequence: [2]u8 = undefined;
                if (c.read(c.STDIN_FILENO, &sequence, 2) == 2 and sequence[0] == '[') {
                    if (sequence[1] == 'A') {
                        selected = if (selected == 0) choices.len - 1 else selected - 1;
                        changed = true;
                    } else if (sequence[1] == 'B') {
                        selected = (selected + 1) % choices.len;
                        changed = true;
                    }
                }
            }
        } else if (byte == 'k' or byte == 'K') {
            selected = if (selected == 0) choices.len - 1 else selected - 1;
            changed = true;
        } else if (byte == 'j' or byte == 'J') {
            selected = (selected + 1) % choices.len;
            changed = true;
        }
        if (changed) {
            std.debug.assert(selected < choices.len);
            first_visible = visibleMenuStart(selected, choices.len);
            try drawConfigMenu(stdout, title, choices, selected, first_visible, true);
        }
    }
}

const ConfigModelChoice = struct {
    id: ?[]const u8,
    label: []const u8,
    owns_label: bool = false,
    custom: bool = false,
};

fn visibleMenuStart(selected: usize, count: usize) usize {
    std.debug.assert(count > 0);
    std.debug.assert(selected < count);
    const visible_count = @min(count, 10);
    if (selected >= visible_count) return selected - visible_count + 1;
    return 0;
}

fn drawConfigMenu(
    stdout: *std.Io.Writer,
    title: []const u8,
    choices: []const []const u8,
    selected: usize,
    first_visible: usize,
    redraw: bool,
) !void {
    std.debug.assert(choices.len > 0);
    const visible_count = @min(choices.len, 10);
    const columns = configMenuColumns();
    std.debug.assert(columns > 0);
    std.debug.assert(selected < choices.len);
    std.debug.assert(first_visible + visible_count <= choices.len);
    if (redraw) {
        try stdout.print("\x1b[{d}A\r\x1b[J", .{visible_count + 1});
    }
    var header_buffer: [512]u8 = undefined;
    const header = try std.fmt.bufPrint(
        &header_buffer,
        "{s} ({d}/{d}; ↑/↓, Enter)",
        .{ title, selected + 1, choices.len },
    );
    try stdout.writeAll(truncateUtf8(header, columns));
    try stdout.writeByte('\n');
    for (choices[first_visible .. first_visible + visible_count], first_visible..) |choice, index| {
        try stdout.writeAll(if (index == selected) "> " else "  ");
        try stdout.writeAll(truncateUtf8(choice, columns -| 2));
        try stdout.writeByte('\n');
    }
    try stdout.flush();
}

fn configMenuColumns() usize {
    var window: c.winsize = undefined;
    if (c.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, &window) == 0 and window.col > 0) {
        std.debug.assert(window.col > 0);
        return window.col;
    }
    return 80;
}

fn readConfigLine(
    allocator: std.mem.Allocator,
    acquirer: DirectoryAcquirer,
    stderr: *std.Io.Writer,
) ![]const u8 {
    return switch (acquirer.readLine(allocator)) {
        .ok => |line| blk: {
            std.debug.assert(line.len <= std.math.maxInt(u32));
            break :blk line;
        },
        .err => |err| {
            try stderr.print("Could not read configuration input: {s}\n", .{@tagName(err)});
            return error.ConfigInputFailed;
        },
    };
}

fn resolveLoopId(explicit_id: ?[]const u8, io: std.Io) ?[]const u8 {
    _ = io;
    std.debug.assert(explicit_id == null or explicit_id.?.len <= std.math.maxInt(u32));
    if (explicit_id) |id| return id;
    const env = std.c.getenv("MATCHA_LOOP_ID") orelse return null;
    const value = std.mem.span(env);
    std.debug.assert(value.len <= std.math.maxInt(u32));
    return if (value.len > 0) value else null;
}

pub fn updateLoop(
    allocator: std.mem.Allocator,
    store: *const loop_store.Store,
    id: []const u8,
    options: loop_options.UpdateOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    var parsed = store.loadState(allocator, id) catch |err|
        return reportLoopStoreError(err, id, stderr);
    defer parsed.deinit();
    var state = parsed.value;
    std.debug.assert(state.id.len > 0);
    std.debug.assert(state.schema_version >= 1);
    switch (options.status) {
        .complete => {
            if (state.status != .active) {
                try stderr.print(
                    "Cannot mark loop {s} complete from status {s}\n",
                    .{ id, @tagName(state.status) },
                );
                return .failure;
            }
            state.status = if (state.verify_enabled) .verifying else .complete;
            state.completion_summary = options.summary;
        },
        .blocked => {
            if (state.status != .active) {
                try stderr.print(
                    "Cannot record blocker for loop {s} from status {s}\n",
                    .{ id, @tagName(state.status) },
                );
                return .failure;
            }
            state.blocked_strikes = @min(
                state.blocked_strikes +| 1,
                loop_store.max_blocked_strikes,
            );
            state.last_blocker_summary = options.summary;
            if (state.blocked_strikes >= loop_store.max_blocked_strikes) {
                state.status = .blocked;
            } else {
                state.status = .active;
            }
            std.debug.assert(state.blocked_strikes <= loop_store.max_blocked_strikes);
        },
    }
    std.debug.assert(state.status != .verifying or state.verify_enabled);
    state.updated_at_ms = @intCast(@max(0, std.Io.Clock.real.now(store.io).toMilliseconds()));
    store.saveState(allocator, state) catch |err| return reportLoopStoreError(err, id, stderr);
    if (options.status == .blocked and state.status == .active) {
        try stdout.print(
            "Blocker recorded (strike {d}/{d}); " ++
                "loop remains active—attempt an alternative path.\n",
            .{ state.blocked_strikes, loop_store.max_blocked_strikes },
        );
    } else {
        try stdout.print("Loop {s} status: {s}\n", .{ id, @tagName(state.status) });
    }
    return .ok;
}

pub fn verifyLoop(
    allocator: std.mem.Allocator,
    store: *const loop_store.Store,
    id: []const u8,
    options: loop_options.VerifyOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    var parsed = store.loadState(allocator, id) catch |err|
        return reportLoopStoreError(err, id, stderr);
    defer parsed.deinit();
    var state = parsed.value;
    if (state.status != .verifying) {
        try stderr.print(
            "Cannot verify loop {s} from status {s}\n",
            .{ id, @tagName(state.status) },
        );
        return .failure;
    }
    std.debug.assert(state.status == .verifying);
    if (options.passed) {
        state.status = .complete;
        std.debug.assert(state.status == .complete);
    } else {
        state.status = .active;
        state.blocked_strikes = 0;
        state.last_verifier_feedback = options.reason;
        std.debug.assert(state.blocked_strikes == 0);
        std.debug.assert(state.status == .active);
    }
    state.updated_at_ms = @intCast(@max(0, std.Io.Clock.real.now(store.io).toMilliseconds()));
    store.saveState(allocator, state) catch |err| return reportLoopStoreError(err, id, stderr);
    try stdout.print(
        "Loop {s} verification: {s}\n",
        .{ id, if (options.passed) "passed" else "rejected" },
    );
    return .ok;
}

fn writeLoopList(
    allocator: std.mem.Allocator,
    store: *const loop_store.Store,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    const ids = store.listLoopIds(allocator) catch |err|
        return reportLoopStoreError(err, "<loops>", stderr);
    defer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }
    try stdout.writeAll("ID\tSTATUS\tBACKEND\tTURNS\tTOKENS\tOBJECTIVE\n");
    for (ids) |id| {
        std.debug.assert(id.len > 0);
        var parsed = store.loadState(allocator, id) catch |err|
            return reportLoopStoreError(err, id, stderr);
        defer parsed.deinit();
        const objective = try oneLineObjective(allocator, parsed.value.objective);
        defer allocator.free(objective);
        const clipped = truncateUtf8(objective, 40);
        std.debug.assert(clipped.len <= objective.len);
        std.debug.assert(clipped.len <= 40);
        try stdout.print("{s}\t{s}\t{s}\t{d}\t{d}\t{s}{s}\n", .{
            id,
            @tagName(parsed.value.status),
            @tagName(parsed.value.backend),
            parsed.value.turns_completed,
            parsed.value.tokens_used,
            clipped,
            if (clipped.len < objective.len) "…" else "",
        });
    }
    return .ok;
}

fn writeLoopShow(
    allocator: std.mem.Allocator,
    store: *const loop_store.Store,
    id: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    var parsed = store.loadState(allocator, id) catch |err|
        return reportLoopStoreError(err, id, stderr);
    defer parsed.deinit();
    const state = parsed.value;
    std.debug.assert(state.id.len > 0);
    std.debug.assert(state.schema_version >= 1);
    try writeLoopShowHeader(stdout, state);
    try writeLoopShowExecution(stdout, state);
    try writeLoopShowVerifier(stdout, state);
    return writeLoopShowHistory(allocator, store, id, stdout, stderr);
}

fn writeLoopShowHeader(stdout: *std.Io.Writer, state: loop_store.LoopState) !void {
    const verifier_label = if (state.verifier_backend) |backend| @tagName(backend) else "default";
    std.debug.assert(verifier_label.len > 0);
    std.debug.assert(state.schema_version >= 1);
    std.debug.assert(@tagName(state.status).len > 0);
    try stdout.print(
        "ID: {s}\nStatus: {s}\nBackend: {s}\nVerifier: {s}\n" ++
            "Verification: {s}\nTurns: {d}\nTokens: {d}\nBudgets: max-turns=",
        .{
            state.id,
            @tagName(state.status),
            @tagName(state.backend),
            verifier_label,
            if (state.verify_enabled) "enabled" else "disabled",
            state.turns_completed,
            state.tokens_used,
        },
    );
    if (state.max_turns) |value| {
        try stdout.print("{d}", .{value});
    } else {
        try stdout.writeAll("unlimited");
    }
    try stdout.writeAll(", token-budget=");
    if (state.token_budget) |value| {
        try stdout.print("{d}", .{value});
    } else {
        try stdout.writeAll("unlimited");
    }
    try stdout.writeAll(", timeout=");
    if (state.timeout_seconds) |value| {
        try stdout.print("{d}s", .{value});
    } else {
        try stdout.writeAll("unlimited");
    }
}

fn writeLoopShowExecution(stdout: *std.Io.Writer, state: loop_store.LoopState) !void {
    std.debug.assert(@tagName(state.backend).len > 0);
    std.debug.assert(state.schema_version >= 1);
    std.debug.assert(@tagName(state.output_mode).len > 0);
    try stdout.print(
        "\nSandbox: {s}",
        .{if (state.sandbox) |policy| @tagName(policy) else "adapter default"},
    );
    try stdout.print("\nExecutable: {s}", .{state.backend_bin orelse @tagName(state.backend)});
    try stdout.print(
        "\nModel: {s}\nYolo: {s}\nSession: {s}\n" ++
            "Working directory: {s}\nObjective:\n{s}\n",
        .{
            state.model orelse "backend default",
            if (state.yolo) "enabled" else "disabled",
            state.worker_session_id orelse "none",
            state.cwd,
            state.objective,
        },
    );
    try stdout.print("Reasoning effort: {s}\n", .{state.reasoning_effort orelse "backend default"});
}

fn writeLoopShowVerifier(stdout: *std.Io.Writer, state: loop_store.LoopState) !void {
    const verifier_execution = loop_runtime.roleSettings(state, .verifier);
    std.debug.assert(verifier_execution.backend == (state.verifier_backend orelse state.backend));
    std.debug.assert(state.schema_version >= 1);
    try stdout.print(
        "Verifier model: {s}\nVerifier executable: {s}\n" ++
            "Verifier reasoning effort: {s}\n",
        .{
            verifier_execution.model orelse "backend default",
            verifier_execution.backend_bin orelse @tagName(verifier_execution.backend),
            verifier_execution.reasoning_effort orelse "backend default",
        },
    );
}

fn writeLoopShowHistory(
    allocator: std.mem.Allocator,
    store: *const loop_store.Store,
    id: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(store.root.len > 0);
    std.debug.assert(id.len > 0);
    const history = store.readRecentTurnLog(allocator, id, 5) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return reportLoopStoreError(err, id, stderr),
    };
    defer allocator.free(history);
    try stdout.writeAll("Recent turns:\n");
    if (history.len == 0) {
        try stdout.writeAll("  (none)\n");
    } else {
        try stdout.print("{s}", .{history});
    }
    return .ok;
}

fn reportLoopStoreError(err: anyerror, id: []const u8, stderr: *std.Io.Writer) !ExitCode {
    std.debug.assert(id.len <= std.math.maxInt(u32));
    if (err == error.FileNotFound or err == error.NotDir) {
        try stderr.print("Loop not found: {s}\n", .{id});
    } else {
        try stderr.print("Loop store error for {s}: {s}\n", .{ id, @errorName(err) });
    }
    return .failure;
}

fn truncateUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and end < text.len and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    std.debug.assert(end <= max_bytes);
    std.debug.assert(end <= text.len);
    return text[0..end];
}

fn oneLineObjective(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (result.items.len > 0) try result.append(allocator, ' ');
        try result.appendSlice(allocator, word);
    }
    const objective = try result.toOwnedSlice(allocator);
    std.debug.assert(objective.len <= text.len);
    std.debug.assert(std.mem.indexOfScalar(u8, objective, '\n') == null);
    return objective;
}

fn writeLoopUsage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const usage = "Usage: matcha loop [prompt] [options] | resume | config | " ++
        "list | show | update | verify | help\n";
    std.debug.assert(std.mem.endsWith(u8, usage, "\n"));
    try writer.writeAll(usage);
}

pub fn writeLoopHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const help_text =
        \\matcha loop
        \\
        \\Usage:
        \\  matcha loop [options]                  Run from configured prompt or piped stdin
        \\  matcha loop [options] <prompt> [options]
        \\  matcha loop --prompt-file <path> [options]
        \\  matcha loop config
        \\  matcha loop resume [<id>|--last] [--objective <new objective>] [execution overrides]
        \\  matcha loop list
        \\  matcha loop show [<id>]
        \\  matcha loop update [<id>] --status <complete|blocked> [--summary <text>]
        \\  matcha loop verify [<id>] --pass | --fail --reason <text>
        \\
        \\Loop callbacks accept MATCHA_LOOP_ID when <id> is omitted.
        \\The default backend is codex; use -b to select droid or agy.
        \\Use matcha loop config to edit user backend, model, turn, and etiquette reminder defaults.
        \\Run options --model, -b, --max-turns, and --unlimited override config defaults.
        \\Prompt may come from positional text, --prompt-file, or piped stdin.
        \\Options work before or after the prompt text.
        \\Options include --yolo, --verifier, --no-verify, --token-budget,
        \\  --timeout, --quiet, and --json.
        \\Verifier overrides: --verifier-model <model>, --verifier-bin <executable>,
        \\  repeatable --verifier-arg=<argument>. Empty model/bin selects native default.
        \\Arguments after -- belong only to the worker in new loops.
        \\Same-backend verifier inherits omitted model, effort, and executable;
        \\  different-backend verifier uses native defaults. Verifier args stay separate.
        \\Execution overrides on run and resume: --env KEY=VALUE, --env-file <path>,
        \\  --path-prepend <dir>, --backend-bin <executable>, --verifier-bin <executable>,
        \\  --model <id>, --verifier-model <id>, --reasoning-effort <level>,
        \\  --verifier-reasoning-effort <level>, --sandbox <policy>, --yolo, --log-dir <dir>.
        \\Env values are literal; env files use KEY=VALUE lines and are flattened into snapshots.
        \\Configured PATH prefixes follow Matcha's callback binary directory in order.
        \\Resume uses saved settings and current ambient env; listed execution overrides persist.
        \\Backend identities cannot change on resume; --config, prompts,
        \\  and verifier args are run-only.
        \\--log-dir creates fresh .log/.jsonl audit files for each invocation and resume.
        \\Audit logs preserve raw backend output; logging failures stop the loop.
        \\--sandbox <workspace-write|danger-full-access|backend-default> selects isolation.
        \\Codex supports the first two; backend-default resets to native policy for all backends.
        \\Read-only cannot support loop callbacks. Sandbox never implies --yolo approval bypass.
        \\--sandbox and --yolo conflict in one layer; either replaces an inherited policy.
        \\--backend-bin <executable> selects one executable; arguments belong after --.
        \\--config <path> selects a project config instead of launch-directory .matcha.json.
        \\Precedence: CLI > project > user defaults > built-ins.
        \\Prompt source: explicit > pipe > configured file.
        \\Prompt files and stdin are limited to 1 MiB; file paths in configs are source-relative.
        \\Context and turn options (run): --context-mode <continue|fresh>, --fresh-context,
        \\  --compact-threshold <1..100[%]|off|none>, --turn-timeout <duration>|off|unlimited,
        \\  --context-window <tokens>, and -y|--yes to skip the startup form.
        \\--fresh-context is shorthand for --context-mode fresh and skips session reuse.
        \\--compact-threshold accepts 1..100 with an optional trailing % and defaults to off.
        \\--turn-timeout accepts durations such as 90s, 10m, or 2h; zero is rejected.
        \\--compact-threshold and --turn-timeout accept off to clear saved defaults;
        \\  turn timeout also accepts unlimited.
        \\Fresh context cannot be combined with a compact threshold percentage,
        \\  and --fresh-context conflicts with --context-mode continue.
        \\Resume patches: --context-mode <continue|fresh>, --compact-threshold <1..100[%]|off|none>,
        \\  --turn-timeout <duration>|off|unlimited, --context-window <tokens>,
        \\  and -i|--configure to open the startup form.
        \\Use matcha loop --help for this help.
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, help_text, "\n"));
    try writer.writeAll(help_text);
}

fn isHelpCommand(command: []const u8) bool {
    std.debug.assert(command.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "--help") or
        std.mem.eql(u8, command, "-h");
}

fn isVersionCommand(command: []const u8) bool {
    std.debug.assert(command.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, command, "version") or
        std.mem.eql(u8, command, "--version") or
        std.mem.eql(u8, command, "-V");
}

pub fn writeVersion(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    std.debug.assert(version.len > 0);
    std.debug.assert(version.len <= std.math.maxInt(u32));
    try writer.print("matcha {s}\n", .{version});
}

fn runRenderCommand(
    allocator: std.mem.Allocator,
    target: render_html.RenderTarget,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    if (args.len > 0 and isHelpCommand(args[0])) {
        switch (target) {
            .plan => try writePlanHelp(stdout),
            .map => try writeMapHelp(stdout),
        }
        return .ok;
    }

    var options: RenderOptions = switch (parseRenderOptions(target, args)) {
        .ok => |parsed| parsed,
        .err => |cli_error| {
            try writeCliError(stderr, cli_error);
            return .usage;
        },
    };
    std.debug.assert(options.target == target);

    switch (normalizeRenderPaths(allocator, &options)) {
        .ok => {},
        .err => |cli_error| {
            try writeCliError(stderr, cli_error);
            return .usage;
        },
    }
    defer allocator.free(options.input);
    defer allocator.free(options.output);

    if (!prepareOutputDirectory(io, stderr, options.output)) {
        return .failure;
    }

    var document = json_input.readJsonDocument(io, allocator, options.input) catch |err| {
        const cli_error: errors.CliError = switch (err) {
            json_input.DocumentParseError.CannotReadInput => .{
                .cannot_read_input = options.input,
            },
            json_input.DocumentParseError.InvalidJson => .{ .invalid_json = options.input },
            json_input.DocumentParseError.OutOfMemory => return error.OutOfMemory,
        };
        try writeCliError(stderr, cli_error);
        return .failure;
    };
    defer document.deinit(allocator);

    switch (target) {
        .plan => try render_html.writePlanHtml(io, options.output, document.title, document.raw),
        .map => try render_html.writeMapHtml(io, options.output, document.title, document.raw),
    }
    try stdout.print("Wrote {s}\n", .{options.output});
    return .ok;
}

fn runPlanReadCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    var document = plan_read.parsePlanReadInput(io, allocator, args) catch |err| {
        switch (err) {
            plan_read.PlanReadError.missing_path,
            plan_read.PlanReadError.extra_arguments,
            plan_read.PlanReadError.invalid_argument,
            => {
                try stderr.print("Usage: matcha plan read <path>\n", .{});
                return .usage;
            },
            plan_read.PlanReadError.missing_home => {
                try stderr.print(
                    "Cannot expand input path: HOME and USERPROFILE are not set\n",
                    .{},
                );
                return .failure;
            },
            plan_read.PlanReadError.cannot_read_input => {
                const input_path = if (args.len > 0) args[0] else "<path>";
                try stderr.print("Cannot read {s}\n", .{input_path});
                return .failure;
            },
            plan_read.PlanReadError.unsupported_input => {
                const input_path = if (args.len > 0) args[0] else "<path>";
                try stderr.print("Unsupported input: {s}\n", .{input_path});
                return .failure;
            },
            plan_read.PlanReadError.invalid_json => {
                const input_path = if (args.len > 0) args[0] else "<path>";
                try stderr.print("Invalid JSON in {s}\n", .{input_path});
                return .failure;
            },
            plan_read.PlanReadError.out_of_memory => {
                return .failure;
            },
        }
    };
    defer document.deinit(allocator);

    const toon = render_toon.renderPlanToon(allocator, document.data) catch |err| switch (err) {
        render_toon.RenderError.NotAnObject => {
            try stderr.print("Invalid plan document: expected JSON object\n", .{});
            return .failure;
        },
        render_toon.RenderError.OutOfMemory => {
            return .failure;
        },
        render_toon.RenderError.MaxDepthExceeded => {
            try stderr.print("Invalid plan document: maximum nesting depth exceeded\n", .{});
            return .failure;
        },
    };
    defer allocator.free(toon);
    std.debug.assert(toon.len <= std.math.maxInt(u32));

    try stdout.print("{s}\n", .{toon});
    return .ok;
}

fn runServeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    if (args.len > 0 and isHelpCommand(args[0])) {
        try writeServeHelp(stdout);
        return .ok;
    }

    var stdin_acquirer = stdinDirectoryAcquirer(io);
    return runServeCommandAcquired(
        allocator,
        io,
        args,
        stdout,
        stderr,
        stdin_acquirer.acquirer(),
        realServerRunner(),
    );
}

pub const ServerRunner = struct {
    context: *anyopaque,
    runFn: *const fn (
        context: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        options: serve_options.ServeOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
    ) anyerror!ExitCode,

    pub fn run(
        self: ServerRunner,
        allocator: std.mem.Allocator,
        io: std.Io,
        options: serve_options.ServeOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
    ) anyerror!ExitCode {
        std.debug.assert(options.port > 0);
        std.debug.assert(options.interval_seconds > 0);
        return self.runFn(self.context, allocator, io, options, stdout, stderr);
    }
};

var real_runner_storage: RealServerRunner = .{};

fn realServerRunner() ServerRunner {
    return .{
        .context = @ptrCast(&real_runner_storage),
        .runFn = RealServerRunner.run,
    };
}

const RealServerRunner = struct {
    fn run(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        io: std.Io,
        options: serve_options.ServeOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
    ) anyerror!ExitCode {
        _ = context;
        std.debug.assert(options.port > 0);
        std.debug.assert(options.interval_seconds > 0);
        return serve.run(allocator, io, options, stdout, stderr);
    }
};

pub fn runServeCommandAcquired(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    runner: ServerRunner,
) !ExitCode {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    if (args.len > 0 and isHelpCommand(args[0])) {
        try writeServeHelp(stdout);
        return .ok;
    }
    const options = (try prepareServeOptions(allocator, io, args, acquirer, stdout, stderr)) orelse
        return .usage;
    defer allocator.free(options.directory);
    std.debug.assert(options.directory.len > 0);
    return runner.run(allocator, io, options, stdout, stderr);
}

fn prepareServeOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    acquirer: DirectoryAcquirer,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !?serve_options.ServeOptions {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    var options: serve_options.ServeOptions = switch (serve_options.parseServeOptions(
        allocator,
        args,
    )) {
        .ok => |parsed| parsed,
        .err => |cli_error| {
            try writeCliError(stderr, cli_error);
            try writeServeUsage(stderr);
            return null;
        },
    };
    std.debug.assert(options.port > 0);
    std.debug.assert(options.interval_seconds > 0);
    if (!options.directory_set) {
        options.directory = switch (acquireServeDirectory(allocator, acquirer, stdout, stderr)) {
            .ok => |entered| entered,
            .err => |cli_error| {
                try writeCliError(stderr, cli_error);
                try writeServeUsage(stderr);
                return null;
            },
        };
    }
    if (!serve_options.validateDirectory(io, options.directory)) {
        defer allocator.free(options.directory);
        try writeCliError(stderr, .{ .not_a_directory = options.directory });
        return null;
    }
    std.debug.assert(options.directory.len > 0);
    return options;
}

pub const DirectoryAcquireResult = union(enum) {
    ok: []const u8,
    err: errors.CliError,
};

pub const DirectoryAcquirer = struct {
    context: *anyopaque,
    isInteractiveFn: *const fn (context: *anyopaque) bool,
    readLineFn: *const fn (
        context: *anyopaque,
        allocator: std.mem.Allocator,
    ) DirectoryAcquireResult,

    pub fn isInteractive(self: DirectoryAcquirer) bool {
        return self.isInteractiveFn(self.context);
    }

    pub fn readLine(self: DirectoryAcquirer, allocator: std.mem.Allocator) DirectoryAcquireResult {
        return self.readLineFn(self.context, allocator);
    }
};

pub fn acquireServeDirectory(
    allocator: std.mem.Allocator,
    acquirer: DirectoryAcquirer,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) DirectoryAcquireResult {
    _ = stderr;
    if (!acquirer.isInteractive()) {
        return .{ .err = .{ .missing_value = "directory" } };
    }

    stdout.writeAll("Directory to serve: ") catch return .{ .err = .{ .path_error = "" } };

    const entered = acquirer.readLine(allocator);
    return switch (entered) {
        .ok => |line| blk: {
            defer allocator.free(line);
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            std.debug.assert(trimmed.len <= line.len);
            if (trimmed.len == 0) break :blk .{ .err = .{ .missing_value = "directory" } };
            const expanded = path.expandHomePath(allocator, trimmed) catch |err| switch (err) {
                error.MissingHome => break :blk .{
                    .err = .{ .missing_home = "entered directory" },
                },
                else => break :blk .{ .err = .{ .path_error = "entered directory" } },
            };
            if (expanded.ptr == trimmed.ptr) {
                const owned = allocator.dupe(u8, expanded) catch break :blk .{
                    .err = .{ .path_error = "entered directory" },
                };
                std.debug.assert(owned.len == expanded.len);
                break :blk .{ .ok = owned };
            }
            break :blk .{ .ok = expanded };
        },
        .err => |e| .{ .err = e },
    };
}

pub fn takeInputLine(allocator: std.mem.Allocator, reader: *std.Io.Reader) DirectoryAcquireResult {
    const maybe_line = reader.takeDelimiter('\n') catch return .{ .err = .{ .path_error = "" } };
    const line = maybe_line orelse return .{ .err = .{ .missing_value = "directory" } };
    const trimmed = std.mem.trimEnd(u8, line, "\r\n");
    std.debug.assert(trimmed.len <= line.len);
    const owned = allocator.dupe(u8, trimmed) catch return .{ .err = .{ .path_error = "" } };
    std.debug.assert(owned.len == trimmed.len);
    return .{ .ok = owned };
}

const StdinDirectoryAcquirer = struct {
    io: std.Io,
    reader: *std.Io.File.Reader,

    fn isInteractiveImpl(context: *anyopaque) bool {
        const self: *StdinDirectoryAcquirer = @ptrCast(@alignCast(context));
        return std.Io.File.stdin().isTty(self.io) catch false;
    }

    fn readLineImpl(context: *anyopaque, allocator: std.mem.Allocator) DirectoryAcquireResult {
        const self: *StdinDirectoryAcquirer = @ptrCast(@alignCast(context));
        return takeInputLine(allocator, &self.reader.interface);
    }

    fn acquirer(self: *StdinDirectoryAcquirer) DirectoryAcquirer {
        return .{
            .context = @ptrCast(self),
            .isInteractiveFn = StdinDirectoryAcquirer.isInteractiveImpl,
            .readLineFn = StdinDirectoryAcquirer.readLineImpl,
        };
    }
};

var stdin_reader_storage: std.Io.File.Reader = undefined;

fn stdinDirectoryAcquirer(io: std.Io) StdinDirectoryAcquirer {
    std.debug.assert(stdin_line_buffer.len > 0);
    stdin_reader_storage = std.Io.File.Reader.init(.stdin(), io, &stdin_line_buffer);
    return .{
        .io = io,
        .reader = &stdin_reader_storage,
    };
}

var stdin_line_buffer: [4096]u8 = undefined;

fn writeServeUsage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const usage = "Usage: matcha serve <directory> [--host <host>] " ++
        "[--port <port>] [--interval <seconds>]\n";
    std.debug.assert(std.mem.endsWith(u8, usage, "\n"));
    try writer.writeAll(usage);
}

pub fn writeServeHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const help_text =
        \\matcha serve
        \\
        \\Usage:
        \\  matcha serve <directory> [options]
        \\
        \\Serve generated Matcha HTML plans and maps from <directory> as a
        \\read-only catalog and artifact browser.
        \\
        \\Arguments:
        \\  <directory>          Root directory to scan for Matcha artifacts
        \\
        \\Behavior:
        \\  - Only regular .html files are considered.
        \\  - Markers determine artifact type:
        \\      plan:  <script id="plan-data" ...>
        \\      map:   <script id="map-data" ...>
        \\    Non-marked HTML is ignored.
        \\  - Scanning is recursive and groups entries by:
        \\      embedded project metadata, then first path segment, then Ungrouped.
        \\  - Artifact routes are read-only:
        \\      /artifacts/<url-encoded-relative-path>
        \\  - Directory is scanned at startup and every 5 seconds by default.
        \\Options:
        \\  --host <host>        Bind address (default: 0.0.0.0)
        \\  --port <port>        Bind port (default: 27004)
        \\  --interval <seconds> Catalog refresh interval in seconds (default: 5)
        \\
        \\The --host, --port, and --interval options accept either a space-separated
        \\value (--port 27004) or an equals-style value (--port=27004).
        \\
        \\By default, --host 0.0.0.0 binds every interface, so peers on your local
        \\network can browse artifacts. Use --host 127.0.0.1 for loopback-only access.
        \\
        \\If no <directory> is provided and this is an interactive terminal, the
        \\command prompts for one path. In non-interactive mode it exits immediately
        \\with usage.
        \\
        \\Examples:
        \\  matcha serve ./artifacts
        \\  matcha serve ~/artifacts --host 127.0.0.1 --port 8080 --interval 10
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, help_text, "\n"));
    try writer.writeAll(help_text);
}

pub fn normalizeRenderPaths(
    allocator: std.mem.Allocator,
    options: *RenderOptions,
) RenderOptionsResult {
    const expanded_input = path.expandHomePath(allocator, options.input) catch |err| {
        switch (err) {
            error.MissingHome => return RenderOptionsResult{
                .err = .{ .missing_home = options.input },
            },
            else => return RenderOptionsResult{ .err = .{ .path_error = options.input } },
        }
    };
    const normalized_input = if (expanded_input.ptr == options.input.ptr)
        allocator.dupe(u8, expanded_input) catch return RenderOptionsResult{
            .err = .{ .path_error = options.input },
        }
    else
        expanded_input;
    const expanded_output = path.expandHomePath(allocator, options.output) catch |err| {
        allocator.free(normalized_input);
        switch (err) {
            error.MissingHome => return RenderOptionsResult{
                .err = .{ .missing_home = options.output },
            },
            else => return RenderOptionsResult{ .err = .{ .path_error = options.output } },
        }
    };
    const normalized_output = if (expanded_output.ptr == options.output.ptr)
        allocator.dupe(u8, expanded_output) catch {
            allocator.free(normalized_input);
            return RenderOptionsResult{ .err = .{ .path_error = options.output } };
        }
    else
        expanded_output;
    std.debug.assert(normalized_input.len == options.input.len);
    std.debug.assert(normalized_output.len == options.output.len);
    options.input = normalized_input;
    options.output = normalized_output;
    return RenderOptionsResult{ .ok = options.* };
}

fn prepareOutputDirectory(io: std.Io, stderr: *std.Io.Writer, output: []const u8) bool {
    const output_parent = path.parentDirectory(output) orelse return true;
    std.debug.assert(output_parent.len > 0);
    std.debug.assert(output_parent.len < output.len);
    std.Io.Dir.cwd().createDirPath(io, output_parent) catch |err| {
        stderr.print("Cannot create output directory {s}: {s}\n", .{
            output_parent,
            @errorName(err),
        }) catch return false;
        return false;
    };
    return true;
}

pub fn parseRenderOptions(
    target: render_html.RenderTarget,
    args: []const []const u8,
) RenderOptionsResult {
    var options: RenderOptions = .{
        .target = target,
        .input = render_html.defaultInput(target),
        .output = render_html.defaultOutput(target),
    };

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        std.debug.assert(index < args.len);
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--input") or std.mem.eql(u8, arg, "-i")) {
            index += 1;
            options.input = readFlagValue(args, index) orelse return .{
                .err = .{ .missing_value = arg },
            };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--input=")) {
            options.input = arg["--input=".len..];
            continue;
        }

        if (std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
            index += 1;
            options.output = readFlagValue(args, index) orelse return .{
                .err = .{ .missing_value = arg },
            };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--output=")) {
            options.output = arg["--output=".len..];
            continue;
        }

        return .{ .err = .{ .unknown_option = arg } };
    }

    std.debug.assert(index == args.len);
    std.debug.assert(options.target == target);
    return .{ .ok = options };
}

fn readFlagValue(args: []const []const u8, index: usize) ?[]const u8 {
    std.debug.assert(index <= args.len);
    if (index >= args.len or std.mem.startsWith(u8, args[index], "-")) {
        return null;
    }
    std.debug.assert(index < args.len);
    std.debug.assert(args[index].len == 0 or args[index][0] != '-');

    return args[index];
}

fn writeCliError(writer: *std.Io.Writer, cli_error: errors.CliError) std.Io.Writer.Error!void {
    std.debug.assert(
        @backingInt(std.meta.activeTag(cli_error)) <
            @typeInfo(errors.CliError).@"union".field_names.len,
    );
    return errors.writeCliError(writer, cli_error);
}

pub fn writeHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const help_text =
        \\matcha
        \\
        \\Usage:
        \\  matcha [command] [options]
        \\
        \\Commands:
        \\  help, --help, -h  Show this help text
        \\  usage            Explain CLI usage and input formats for LLMs
        \\  version          Show the CLI version
        \\  plan             Render a plan based on the given input
        \\  map              Render a map based on the given input
        \\  serve            Serve generated Matcha HTML artifacts on the local network
        \\  loop             Run or inspect a persistent autonomous loop
        \\  etiquette        Install native hooks and read hook events
        \\
        \\Plan commands:
        \\  matcha plan --help              Show detailed help for plan rendering
        \\  matcha plan read <path>         Print a matcha plan as TOON to stdout
        \\
        \\Map commands:
        \\  matcha map --help               Show detailed help for map rendering
        \\
        \\Serve commands:
        \\  matcha serve --help             Show detailed help for serve mode
        \\
        \\Loop commands:
        \\  matcha loop --help              Show loop commands and options
        \\
        \\Options:
        \\  -i, --input <path>    JSON file to render
        \\  -o, --output <path>   HTML file to write
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, help_text, "\n"));
    try writer.writeAll(help_text);
}

pub fn writePlanHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const help_text =
        \\matcha plan
        \\
        \\Usage:
        \\  matcha plan [options]
        \\  matcha plan read <path>
        \\
        \\Render a plan JSON file to a self-contained HTML page. Without --input, it reads
        \\examples/sample_plan.json; without --output, it writes dist/plan.html.
        \\
        \\Options:
        \\  -i, --input <path>    Plan JSON file to render
        \\  -o, --output <path>   HTML file to write
        \\
        \\Read subcommand:
        \\  matcha plan read <path>  Print a matcha plan as TOON to stdout. The path can be
        \\                        raw plan JSON or a matcha-generated plan HTML file.
        \\
        \\Plan input format:
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, help_text, "\n"));
    try writer.writeAll(help_text);
    try writeIndentedTrimmed(writer, assets.llm_output_format.contents);
}

pub fn writeMapHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const help_text =
        \\matcha map
        \\
        \\Usage:
        \\  matcha map [options]
        \\
        \\Render a UML-style map JSON file to a self-contained HTML page. Without --input,
        \\it reads examples/sample_map.json; without --output, it writes dist/map.html.
        \\
        \\Options:
        \\  -i, --input <path>    Map JSON file to render
        \\  -o, --output <path>   HTML file to write
        \\
        \\Map input format:
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, help_text, "\n"));
    try writer.writeAll(help_text);
    try writeIndentedTrimmed(writer, assets.llm_uml_output_format.contents);
}

pub fn writeUsageGuide(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const guide_header =
        \\matcha usage for LLMs
        \\
        \\Purpose:
        \\  matcha turns structured JSON into self-contained HTML artifacts.
        \\  Use "matcha plan" for implementation plans.
        \\  Use "matcha map" for semantic UML-style diagrams.
        \\
        \\Commands:
        \\  matcha plan --input path/to/plan.json --output path/to/plan.html
        \\  matcha map --input path/to/map.json --output path/to/map.html
        \\  matcha plan read path/to/plan.json          Print TOON to stdout
        \\  matcha plan read path/to/plan.html          Read a generated plan HTML as TOON
        \\  matcha loop --help                         Run or inspect a persistent loop
        \\  matcha loop resume --last                  Resume the most recent paused loop
        \\
        \\Defaults:
        \\  matcha plan reads examples/sample_plan.json and writes dist/plan.html.
        \\  matcha map reads examples/sample_map.json and writes dist/map.html.
        \\
        \\Path rules:
        \\  --input is a JSON file matching the selected command format.
        \\  --output is the HTML file to write.
        \\  Parent directories for --output are created automatically.
        \\  Quoted home paths such as "~/clankers/file.html" are expanded by matcha.
        \\
        \\LLM workflow:
        \\  1. Decide whether the requested artifact is a plan or map.
        \\  2. Produce exactly one valid JSON object matching the format below.
        \\  3. Save that JSON to a file.
        \\  4. Run the matching matcha command with --input and --output.
        \\  5. Do not put Markdown fences or commentary in the JSON input file.
        \\  6. To read an existing plan as TOON, run `matcha plan read <path>`.
        \\  7. No --output option exists for plan read; redirect stdout (`> plan.toon`) or pipe it.
        \\  8. Resume a paused autonomous loop with `matcha loop resume [<id>|--last]`; use
        \\     `--objective "..."` to replace its objective when resuming.
        \\
        \\Reading plans as TOON:
        \\  Use `matcha plan read` when you need to consume an existing plan without parsing
        \\  JSON or scraping rendered HTML. The command is deterministic, offline, and writes
        \\  to stdout only.
        \\
        \\Plan input format:
        \\
    ;
    std.debug.assert(std.mem.endsWith(u8, guide_header, "\n"));
    try writer.writeAll(guide_header);
    try writeIndentedTrimmed(writer, assets.llm_output_format.contents);
    const map_header =
        \\
        \\Map input format:
        \\
    ;
    std.debug.assert(std.mem.startsWith(u8, map_header, "\n"));
    try writer.writeAll(map_header);
    try writeIndentedTrimmed(writer, assets.llm_uml_output_format.contents);
    try writer.writeByte('\n');
}

fn writeIndentedTrimmed(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    std.debug.assert(trimmed.len <= text.len);
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        const clean = std.mem.trim(u8, line, "\r");
        std.debug.assert(clean.len <= line.len);
        try writer.writeAll("  ");
        try writer.writeAll(clean);
        try writer.writeByte('\n');
    }
}
