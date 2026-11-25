const std = @import("std");
const c = std.c;

const assets = @import("render/assets.zig");
const errors = @import("errors.zig");
const path = @import("path.zig");
const json_input = @import("json_input.zig");
const render_html = @import("render/render_html.zig");
const render_toon = @import("render/render_toon.zig");
const plan_read = @import("plan_read.zig");
const serve_options = @import("serve/serve_options.zig");
const serve = @import("serve/serve.zig");
const loop_options = @import("loop/loop_options.zig");
const loop_config = @import("loop/loop_config.zig");
const loop_models = @import("loop/loop_models.zig");
const loop_store = @import("loop/loop_store.zig");
const loop_runtime = @import("loop/loop.zig");
const loop_backend = @import("loop/loop_backend.zig");
const etiquette = @import("etiquette/etiquette.zig");
const etiquette_agy = @import("etiquette/etiquette_agy.zig");
const etiquette_codex = @import("etiquette/etiquette_codex.zig");
const etiquette_droid = @import("etiquette/etiquette_droid.zig");
const etiquette_hooks = @import("etiquette/etiquette_hooks.zig");
const etiquette_install = @import("etiquette/etiquette_install.zig");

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

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    const exit_code = runArgsRuntime(init.gpa, args, init.io, stdout, stderr, null, init.environ_map, null) catch |err| blk: {
        try stderr.print("Internal error: {s}\n", .{@errorName(err)});
        break :blk ExitCode.failure;
    };
    try stdout.flush();
    try stderr.flush();

    if (exit_code != .ok) {
        std.process.exit(@backingInt(exit_code));
    }
}

pub fn runArgs(allocator: std.mem.Allocator, args: []const []const u8, io: std.Io, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !ExitCode {
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    if (std.c.getenv("PATH")) |path_value| try environment.put("PATH", std.mem.span(path_value));
    return runArgsRuntime(allocator, args, io, stdout, stderr, null, &environment, null);
}

fn runArgsWithLoopStoreRoot(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
) !ExitCode {
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    if (std.c.getenv("PATH")) |path_value| try environment.put("PATH", std.mem.span(path_value));
    return runArgsRuntime(allocator, args, io, stdout, stderr, store_root, &environment, null);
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
    return runArgsRuntimeWithInputs(allocator, args, io, stdout, stderr, store_root, parent_environment, runner_override, null);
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

    if (std.mem.eql(u8, command, "etiquette")) {
        return runEtiquetteCommand(allocator, io, args[1..], stdout, stderr, parent_environment, runtime_inputs);
    }

    if (std.mem.eql(u8, command, "plan")) {
        if (args.len > 1 and std.mem.eql(u8, args[1], "read")) {
            return runPlanReadCommand(allocator, io, args[2..], stdout, stderr);
        }
        return runRenderCommand(allocator, .plan, io, args[1..], stdout, stderr);
    }

    if (std.mem.eql(u8, command, "map")) {
        return runRenderCommand(allocator, .map, io, args[1..], stdout, stderr);
    }

    if (std.mem.eql(u8, command, "serve")) {
        return runServeCommand(allocator, io, args[1..], stdout, stderr);
    }

    if (std.mem.eql(u8, command, "loop")) {
        return runLoopCommand(allocator, io, args[1..], stdout, stderr, store_root, parent_environment, runner_override);
    }

    try writeHelp(stdout);
    try stdout.writeByte('\n');
    try stderr.print("Unknown command: {s}\n", .{command});
    return .usage;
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
    if (args.len == 0 or isHelpCommand(args[0])) {
        try writeEtiquetteUsage(stdout);
        return .ok;
    }
    if (std.mem.eql(u8, args[0], "enable")) {
        return runEtiquetteTargetCommand(allocator, .enable, io, args[1..], stdout, stderr, parent_environment, runtime_inputs);
    }
    if (std.mem.eql(u8, args[0], "disable")) {
        return runEtiquetteTargetCommand(allocator, .disable, io, args[1..], stdout, stderr, parent_environment, runtime_inputs);
    }
    if (std.mem.eql(u8, args[0], "hook")) {
        if (args.len == 2) {
            if (std.mem.eql(u8, args[1], "codex")) {
                return runEtiquetteHookAdapter(allocator, .codex, null, io, stdout, stderr, parent_environment, runtime_inputs);
            }
            if (std.mem.eql(u8, args[1], "droid")) {
                return runEtiquetteHookAdapter(allocator, .droid, null, io, stdout, stderr, parent_environment, runtime_inputs);
            }
        }
        if (args.len == 3 and std.mem.eql(u8, args[1], "agy")) {
            if (etiquette_agy.kindFromCommandName(args[2])) |kind| {
                return runEtiquetteHookAdapter(allocator, .agy, kind, io, stdout, stderr, parent_environment, runtime_inputs);
            }
        }
        try stderr.writeAll("Unknown etiquette hook adapter.\n");
        try writeEtiquetteUsage(stderr);
        return .usage;
    }
    try stderr.print("Unknown etiquette command: {s}\n", .{args[0]});
    try writeEtiquetteUsage(stderr);
    return .usage;
}

const EtiquetteAction = enum {
    enable,
    disable,

    fn name(self: EtiquetteAction) []const u8 {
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
    var target_count: usize = 0;
    for (args) |name| {
        const target = etiquette_install.targetFromName(name) orelse {
            try stderr.print("Unknown etiquette {s} harness: {s}\n", .{ action.name(), name });
            try writeEtiquetteUsage(stderr);
            return .usage;
        };
        if (std.mem.indexOfScalar(etiquette_install.Target, target_buffer[0..target_count], target) != null) continue;
        if (target_count == target_buffer.len) {
            try stderr.print("Too many etiquette {s} harnesses.\n", .{action.name()});
            try writeEtiquetteUsage(stderr);
            return .usage;
        }
        target_buffer[target_count] = target;
        target_count += 1;
    }

    if (target_count == 0) {
        const installed = try etiquette_install.installedTargetsAlloc(session_allocator, io, parent_environment);
        if (installed.len == 0) {
            try stderr.print("No installed supported harnesses found. Pass a harness explicitly, for example: matcha etiquette {s} codex\n", .{action.name()});
            try writeEtiquetteUsage(stderr);
            return .usage;
        }
        if (installed.len > target_buffer.len) {
            try stderr.writeAll("Too many installed etiquette harnesses.\n");
            return .usage;
        }
        @memcpy(target_buffer[0..installed.len], installed);
        target_count = installed.len;
    }

    const inputs: etiquette_install.InstallInputs = .{
        .environment = parent_environment,
        .matcha_exe_path = if (runtime_inputs) |runtime| runtime.install_matcha_exe else null,
        .cwd = if (runtime_inputs) |runtime| runtime.install_cwd else null,
        .git_program = if (runtime_inputs) |runtime| runtime.install_git_program orelse "git" else "git",
    };
    switch (action) {
        .enable => etiquette_install.enable(
            session_allocator,
            io,
            inputs,
            target_buffer[0..target_count],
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
            target_buffer[0..target_count],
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
        .codex => try etiquette_codex.handle(session_allocator, io, parent_environment, options, input, stdout, stderr),
        .droid => try etiquette_droid.handle(session_allocator, io, parent_environment, options, input, stdout, stderr),
        .agy => try etiquette_agy.handle(session_allocator, io, parent_environment, options, kind orelse .unknown, input, stdout, stderr),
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
        return self.load() catch |err| {
            try self.stderr.print("Etiquette hook: cannot read reminder interval: {s}; using {d}.\n", .{
                @errorName(err),
                etiquette.default_reminder_every,
            });
            return etiquette.default_reminder_every;
        };
    }

    fn load(self: *HookIntervalContext) !u32 {
        if (self.config_path) |config_path| {
            return loop_config.loadEtiquetteReminderEveryAtPath(self.allocator, self.io, config_path, self.stderr);
        }
        return loop_config.loadEtiquetteReminderEvery(self.allocator, self.io, self.stderr);
    }
};

fn readHookInput(io: std.Io, allocator: std.mem.Allocator, stderr: *std.Io.Writer) ![]const u8 {
    var buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &buffer);
    return reader.interface.allocRemaining(allocator, .limited(etiquette_hooks.max_event_bytes)) catch |err| {
        try stderr.print("Cannot read hook stdin (maximum 1 MiB): {s}\n", .{@errorName(err)});
        return "";
    };
}

fn writeEtiquetteUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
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
    );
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
    return runLoopCommandWithInputs(allocator, io, args, stdout, stderr, store_root, parent_environment, runner_override, null);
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
    defer store.deinit();

    switch (command) {
        .run => |run_options| {
            const user_path = if (inputs == null) try loop_config.configPathAlloc(allocator) else null;
            defer if (user_path) |v| allocator.free(v);
            var resolved = loop_config.resolve(allocator, io, run_options, if (inputs) |v| v.user_path else user_path, run_options.config_path orelse (if (inputs) |v| v.project_path else ".matcha.json"), stderr) catch return .failure;
            defer resolved.deinit();
            var effective_options = resolved.run;
            const a = resolved.arena.allocator();
            if (!run_options.prompt_explicit and run_options.prompt_file == null and (inputs != null or !(std.Io.File.stdin().isTty(io) catch true))) {
                var buffer: [4096]u8 = undefined;
                var reader = std.Io.File.stdin().reader(io, &buffer);
                const bytes = if (inputs) |v| v.stdin_bytes else reader.interface.allocRemaining(a, .limited(1024 * 1024)) catch |err| {
                    try stderr.print("Cannot read prompt stdin (maximum 1 MiB): {s}\n", .{@errorName(err)});
                    return .failure;
                };
                if (std.mem.trim(u8, bytes, " \t\r\n").len != 0) effective_options.prompt = bytes;
            }
            if (!run_options.prompt_explicit and effective_options.prompt.len == 0) {
                if (effective_options.prompt_file) |prompt_path| {
                    effective_options.prompt = std.Io.Dir.cwd().readFileAlloc(io, prompt_path, a, .limited(1024 * 1024)) catch |err| {
                        try stderr.print("Cannot read prompt file {s} (maximum 1 MiB): {s}\n", .{ prompt_path, @errorName(err) });
                        return .failure;
                    };
                }
            }
            if (std.mem.trim(u8, effective_options.prompt, " \t\r\n").len == 0) {
                try writeCliError(stderr, .missing_prompt);
                return .usage;
            }
            var real_runner: loop_backend.RealBackendRunner = .{};
            const services: loop_runtime.Services = .{
                .allocator = allocator,
                .io = io,
                .store = &store,
                .parent_environment = parent_environment,
                .runner = runner_override orelse real_runner.runner(),
                .stdout = stdout,
                .stderr = stderr,
            };
            return switch (try loop_runtime.run(services, effective_options)) {
                .ok => .ok,
                .failure => .failure,
            };
        },
        .@"resume" => |resume_options| {
            var id: ?[]const u8 = resume_options.id;
            var owned_id: ?[]const u8 = null;
            defer if (owned_id) |value| allocator.free(value);
            if (resume_options.last) {
                owned_id = try store.resolveLatestLoopId();
                id = owned_id;
            }
            const resolved_id = id orelse {
                try stderr.writeAll("No loop to resume; create one with matcha loop or pass an id.\n");
                return .usage;
            };
            var real_runner: loop_backend.RealBackendRunner = .{};
            const services: loop_runtime.Services = .{
                .allocator = allocator,
                .io = io,
                .store = &store,
                .parent_environment = parent_environment,
                .runner = runner_override orelse real_runner.runner(),
                .stdout = stdout,
                .stderr = stderr,
            };
            return switch (loop_runtime.resumeLoopWithOptions(services, resolved_id, resume_options) catch |err| {
                if (err == error.LoopCannotResume) {
                    try stderr.print("Cannot resume loop {s} from its current status\n", .{resolved_id});
                    return .failure;
                }
                if (err == error.FileNotFound or err == error.NotDir) return reportLoopStoreError(err, resolved_id, stderr);
                return err;
            }) {
                .ok => .ok,
                .failure => .failure,
            };
        },
        .list => return writeLoopList(&store, stdout, stderr),
        .show => |options| {
            const id = resolveLoopId(options.id, io) orelse {
                try stderr.writeAll("Loop ID required; pass <id> or set MATCHA_LOOP_ID\n");
                return .usage;
            };
            return writeLoopShow(&store, id, stdout, stderr);
        },
        .update => |options| {
            const id = resolveLoopId(options.id, io) orelse {
                try stderr.writeAll("Loop ID required; pass <id> or set MATCHA_LOOP_ID\n");
                return .usage;
            };
            return updateLoop(&store, id, options, stdout, stderr);
        },
        .verify => |options| {
            const id = resolveLoopId(options.id, io) orelse {
                try stderr.writeAll("Loop ID required; pass <id> or set MATCHA_LOOP_ID\n");
                return .usage;
            };
            return verifyLoop(&store, id, options, stdout, stderr);
        },
        else => unreachable,
    }
}

const ConfigSelector = struct {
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
        return selectConfigOption(stdout, title, choices, initial);
    }
};

fn realConfigSelector() ConfigSelector {
    return .{ .context = undefined, .selectFn = RealConfigSelector.selectFn };
}

fn runLoopConfig(allocator: std.mem.Allocator, io: std.Io, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !ExitCode {
    var input = stdinDirectoryAcquirer(io);
    return runLoopConfigWith(allocator, io, stdout, stderr, input.acquirer(), realConfigSelector(), null);
}

fn runLoopConfigWith(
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

    var config: loop_config.Config = .{};
    var parsed: ?std.json.Parsed(loop_config.Config) = loop_config.loadAtPathWithDiagnostic(allocator, io, effective_path, stderr) catch |err| blk: {
        if (err != error.FileNotFound) return .failure;
        break :blk null;
    };
    defer if (parsed) |*value| value.deinit();
    if (parsed) |*value| {
        config = value.value;
        if (config.model) |model| {
            config.model = null;
            config.model = try allocator.dupe(u8, model);
        }
    }
    defer if (config.model) |model| allocator.free(model);

    if (!acquirer.isInteractive()) {
        try stderr.writeAll("matcha loop config requires an interactive terminal.\n");
        return .usage;
    }

    const backend_choices = [_][]const u8{ "codex", "droid", "agy" };
    const backend_index: usize = switch (config.backend) {
        .codex => 0,
        .droid => 1,
        .agy => 2,
    };
    const previous_backend = config.backend;
    config.backend = switch (try selector.select(stdout, "Default harness", &backend_choices, backend_index)) {
        0 => .codex,
        1 => .droid,
        2 => .agy,
        else => unreachable,
    };
    if (config.backend != previous_backend) {
        if (config.model) |old_model| allocator.free(old_model);
        config.model = null;
    }

    var discovery_binary: ?[]const u8 = null;
    defer if (discovery_binary) |v| allocator.free(v);
    if (config.backend == previous_backend) {
        if (config.backend_bin) |v| {
            discovery_binary = try loop_config.resolveExecutablePath(allocator, io, std.fs.path.dirname(effective_path) orelse ".", v);
        }
    }
    var catalog = try loop_models.load(allocator, io, config.backend, discovery_binary);
    defer catalog.deinit();
    var model_choices: std.ArrayList(ConfigModelChoice) = .empty;
    defer {
        for (model_choices.items) |choice| if (choice.owns_label) allocator.free(choice.label);
        model_choices.deinit(allocator);
    }
    try model_choices.append(allocator, .{ .id = null, .label = "Harness default (no model override)" });
    var selected_model: usize = 0;
    var has_saved_model = false;
    for (catalog.items.items) |model| {
        const label = try std.fmt.allocPrint(allocator, "{s} [{s}]", .{ model.name, model.id });
        errdefer allocator.free(label);
        const index = model_choices.items.len;
        try model_choices.append(allocator, .{ .id = model.id, .label = label, .owns_label = true });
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
            try model_choices.append(allocator, .{ .id = saved, .label = label, .owns_label = true });
        }
    }
    const custom_model_choice = model_choices.items.len;
    try model_choices.append(allocator, .{ .id = null, .label = "Enter a custom model ID", .custom = true });
    const model_labels = try allocator.alloc([]const u8, model_choices.items.len);
    defer allocator.free(model_labels);
    for (model_choices.items, 0..) |choice, index| model_labels[index] = choice.label;
    const selected_choice = try selector.select(stdout, "Default model", model_labels, selected_model);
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
    } else if (model_choices.items[selected_choice].id) |selected_id| {
        const owned_model = try allocator.dupe(u8, selected_id);
        if (config.model) |old_model| allocator.free(old_model);
        config.model = owned_model;
    } else {
        if (config.model) |old_model| allocator.free(old_model);
        config.model = null;
    }

    const turn_choices = [_][]const u8{ "unlimited", "set a maximum" };
    const turn_selection = try selector.select(stdout, "Turn limit", &turn_choices, if (config.max_turns == null) 0 else 1);
    if (turn_selection == 0) {
        config.max_turns = null;
    } else {
        try stdout.print("Maximum turns (current: {d}): ", .{config.max_turns orelse 10});
        try stdout.flush();
        const turns_line = try readConfigLine(allocator, acquirer, stderr);
        defer allocator.free(turns_line);
        const turns_value = std.mem.trim(u8, turns_line, " \t\r\n");
        config.max_turns = std.fmt.parseInt(u32, turns_value, 10) catch {
            try stderr.writeAll("Maximum turns must be a positive integer.\n");
            return .usage;
        };
        if (config.max_turns.? == 0) {
            try stderr.writeAll("Maximum turns must be a positive integer.\n");
            return .usage;
        }
    }

    try stdout.print("Etiquette reminder interval (every N worker submissions, current: {d}): ", .{config.etiquette_reminder_every});
    try stdout.flush();
    const etiquette_line = try readConfigLine(allocator, acquirer, stderr);
    defer allocator.free(etiquette_line);
    const etiquette_value = std.mem.trim(u8, etiquette_line, " \t\r\n");
    config.etiquette_reminder_every = std.fmt.parseInt(u32, etiquette_value, 10) catch {
        try stderr.writeAll("Etiquette reminder interval must be a positive integer.\n");
        return .usage;
    };
    if (config.etiquette_reminder_every == 0) {
        try stderr.writeAll("Etiquette reminder interval must be a positive integer.\n");
        return .usage;
    }

    const saved_path = loop_config.saveAtPath(allocator, io, try allocator.dupe(u8, effective_path), config) catch |err| {
        try stderr.print("Cannot save matcha loop config: {s}\n", .{@errorName(err)});
        return .failure;
    };
    defer allocator.free(saved_path);
    try stdout.print("Saved matcha loop defaults to {s}\n", .{saved_path});
    return .ok;
}

fn selectConfigOption(stdout: *std.Io.Writer, title: []const u8, choices: []const []const u8, initial: usize) !usize {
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
    const visible_count = @min(count, 10);
    if (selected >= visible_count) return selected - visible_count + 1;
    return 0;
}

fn drawConfigMenu(stdout: *std.Io.Writer, title: []const u8, choices: []const []const u8, selected: usize, first_visible: usize, redraw: bool) !void {
    const visible_count = @min(choices.len, 10);
    const columns = configMenuColumns();
    if (redraw) {
        try stdout.print("\x1b[{d}A\r\x1b[J", .{visible_count + 1});
    }
    var header_buffer: [512]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buffer, "{s} ({d}/{d}; ↑/↓, Enter)", .{ title, selected + 1, choices.len });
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
    if (c.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, &window) == 0 and window.col > 0) return window.col;
    return 80;
}

fn readConfigLine(allocator: std.mem.Allocator, acquirer: DirectoryAcquirer, stderr: *std.Io.Writer) ![]const u8 {
    return switch (acquirer.readLine(allocator)) {
        .ok => |line| line,
        .err => |err| {
            try stderr.print("Could not read configuration input: {s}\n", .{@tagName(err)});
            return error.ConfigInputFailed;
        },
    };
}

fn resolveLoopId(explicit_id: ?[]const u8, io: std.Io) ?[]const u8 {
    _ = io;
    if (explicit_id) |id| return id;
    const env = std.c.getenv("MATCHA_LOOP_ID") orelse return null;
    const value = std.mem.span(env);
    return if (value.len > 0) value else null;
}

fn updateLoop(store: *const loop_store.Store, id: []const u8, options: loop_options.UpdateOptions, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !ExitCode {
    var parsed = store.loadState(id) catch |err| return reportLoopStoreError(err, id, stderr);
    defer parsed.deinit();
    var state = parsed.value;
    switch (options.status) {
        .complete => {
            if (state.status != .active) {
                try stderr.print("Cannot mark loop {s} complete from status {s}\n", .{ id, @tagName(state.status) });
                return .failure;
            }
            state.status = if (state.verify_enabled) .verifying else .complete;
            state.completion_summary = options.summary;
        },
        .blocked => {
            if (state.status != .active) {
                try stderr.print("Cannot record blocker for loop {s} from status {s}\n", .{ id, @tagName(state.status) });
                return .failure;
            }
            state.blocked_strikes = @min(state.blocked_strikes +| 1, loop_store.max_blocked_strikes);
            state.last_blocker_summary = options.summary;
            if (state.blocked_strikes >= loop_store.max_blocked_strikes) {
                state.status = .blocked;
            } else {
                state.status = .active;
            }
        },
    }
    state.updated_at_ms = @intCast(@max(0, std.Io.Clock.real.now(store.io).toMilliseconds()));
    store.saveState(state) catch |err| return reportLoopStoreError(err, id, stderr);
    if (options.status == .blocked and state.status == .active) {
        try stdout.print("Blocker recorded (strike {d}/{d}); loop remains active—attempt an alternative path.\n", .{ state.blocked_strikes, loop_store.max_blocked_strikes });
    } else {
        try stdout.print("Loop {s} status: {s}\n", .{ id, @tagName(state.status) });
    }
    return .ok;
}

fn verifyLoop(store: *const loop_store.Store, id: []const u8, options: loop_options.VerifyOptions, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !ExitCode {
    var parsed = store.loadState(id) catch |err| return reportLoopStoreError(err, id, stderr);
    defer parsed.deinit();
    var state = parsed.value;
    if (state.status != .verifying) {
        try stderr.print("Cannot verify loop {s} from status {s}\n", .{ id, @tagName(state.status) });
        return .failure;
    }
    if (options.passed) {
        state.status = .complete;
    } else {
        state.status = .active;
        state.blocked_strikes = 0;
        state.last_verifier_feedback = options.reason;
    }
    state.updated_at_ms = @intCast(@max(0, std.Io.Clock.real.now(store.io).toMilliseconds()));
    store.saveState(state) catch |err| return reportLoopStoreError(err, id, stderr);
    try stdout.print("Loop {s} verification: {s}\n", .{ id, if (options.passed) "passed" else "rejected" });
    return .ok;
}

fn writeLoopList(store: *const loop_store.Store, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !ExitCode {
    const ids = store.listLoopIds() catch |err| return reportLoopStoreError(err, "<loops>", stderr);
    defer {
        for (ids) |id| store.allocator.free(id);
        store.allocator.free(ids);
    }
    try stdout.writeAll("ID\tSTATUS\tBACKEND\tTURNS\tTOKENS\tOBJECTIVE\n");
    for (ids) |id| {
        var parsed = store.loadState(id) catch |err| return reportLoopStoreError(err, id, stderr);
        defer parsed.deinit();
        const objective = try oneLineObjective(store.allocator, parsed.value.objective);
        defer store.allocator.free(objective);
        const clipped = truncateUtf8(objective, 40);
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

fn writeLoopShow(store: *const loop_store.Store, id: []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !ExitCode {
    var parsed = store.loadState(id) catch |err| return reportLoopStoreError(err, id, stderr);
    defer parsed.deinit();
    const state = parsed.value;
    try stdout.print("ID: {s}\nStatus: {s}\nBackend: {s}\nVerifier: {s}\nVerification: {s}\nTurns: {d}\nTokens: {d}\nBudgets: max-turns=", .{
        state.id,                                                               @tagName(state.status),                              @tagName(state.backend),
        if (state.verifier_backend) |backend| @tagName(backend) else "default", if (state.verify_enabled) "enabled" else "disabled", state.turns_completed,
        state.tokens_used,
    });
    if (state.max_turns) |value| try stdout.print("{d}", .{value}) else try stdout.writeAll("unlimited");
    try stdout.writeAll(", token-budget=");
    if (state.token_budget) |value| try stdout.print("{d}", .{value}) else try stdout.writeAll("unlimited");
    try stdout.writeAll(", timeout=");
    if (state.timeout_seconds) |value| try stdout.print("{d}s", .{value}) else try stdout.writeAll("unlimited");
    try stdout.print("\nSandbox: {s}", .{if (state.sandbox) |policy| @tagName(policy) else "adapter default"});
    try stdout.print("\nExecutable: {s}", .{state.backend_bin orelse @tagName(state.backend)});
    try stdout.print("\nModel: {s}\nYolo: {s}\nSession: {s}\nWorking directory: {s}\nObjective:\n{s}\n", .{
        state.model orelse "backend default",
        if (state.yolo) "enabled" else "disabled",
        state.worker_session_id orelse "none",
        state.cwd,
        state.objective,
    });
    try stdout.print("Reasoning effort: {s}\n", .{state.reasoning_effort orelse "backend default"});
    const verifier_execution = loop_runtime.roleSettings(state, .verifier);
    try stdout.print("Verifier model: {s}\nVerifier executable: {s}\nVerifier reasoning effort: {s}\n", .{
        verifier_execution.model orelse "backend default",
        verifier_execution.backend_bin orelse @tagName(verifier_execution.backend),
        verifier_execution.reasoning_effort orelse "backend default",
    });
    const history = store.readRecentTurnLog(id, 5) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return reportLoopStoreError(err, id, stderr),
    };
    defer store.allocator.free(history);
    try stdout.writeAll("Recent turns:\n");
    if (history.len == 0) try stdout.writeAll("  (none)\n") else try stdout.print("{s}", .{history});
    return .ok;
}

fn reportLoopStoreError(err: anyerror, id: []const u8, stderr: *std.Io.Writer) !ExitCode {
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
    return result.toOwnedSlice(allocator);
}

fn writeLoopUsage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("Usage: matcha loop [prompt] [options] | resume | config | list | show | update | verify | help\n");
}

pub fn writeLoopHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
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
        \\Prompt may come from positional text, --prompt-file, or piped stdin. Options work before or after text.
        \\Options include --yolo, --verifier, --no-verify, --token-budget, --timeout, --quiet, and --json.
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
        \\Backend identities cannot change on resume; --config, prompts, and verifier args are run-only.
        \\--log-dir creates fresh .log/.jsonl audit files for each invocation and resume.
        \\Audit logs preserve raw backend output; logging failures stop the loop.
        \\--sandbox <workspace-write|danger-full-access|backend-default> selects isolation.
        \\Codex supports the first two; backend-default resets to native policy for all backends.
        \\Read-only cannot support loop callbacks. Sandbox never implies --yolo approval bypass.
        \\--sandbox and --yolo conflict in one layer; either replaces an inherited policy.
        \\--backend-bin <executable> selects one executable; arguments belong after --.
        \\--config <path> selects a project config instead of launch-directory .matcha.json.
        \\Precedence: CLI > project > user defaults > built-ins. Prompt: explicit > pipe > configured file.
        \\Prompt files and stdin are limited to 1 MiB; file paths in configs are source-relative.
        \\Use matcha loop --help for this help.
        \\
    );
}

fn isHelpCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "help") or
        std.mem.eql(u8, command, "--help") or
        std.mem.eql(u8, command, "-h");
}

fn isVersionCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "version") or
        std.mem.eql(u8, command, "--version") or
        std.mem.eql(u8, command, "-V");
}

pub fn writeVersion(writer: *std.Io.Writer) std.Io.Writer.Error!void {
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
            json_input.DocumentParseError.CannotReadInput => .{ .cannot_read_input = options.input },
            json_input.DocumentParseError.InvalidJson => .{ .invalid_json = options.input },
            json_input.DocumentParseError.OutOfMemory => return error.OutOfMemory,
        };
        try writeCliError(stderr, cli_error);
        return .failure;
    };
    defer document.deinit();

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
    var document = plan_read.parsePlanReadInput(io, allocator, args) catch |err| {
        switch (err) {
            plan_read.PlanReadError.missing_path, plan_read.PlanReadError.extra_arguments, plan_read.PlanReadError.invalid_argument => {
                try stderr.print("Usage: matcha plan read <path>\n", .{});
                return .usage;
            },
            plan_read.PlanReadError.missing_home => {
                try stderr.print("Cannot expand input path: HOME and USERPROFILE are not set\n", .{});
                return .failure;
            },
            plan_read.PlanReadError.cannot_read_input => {
                const input_path = if (args.len > 0) args[0] else "<path>";
                try stderr.print("Cannot read {s}\n", .{input_path});
                return .failure;
            },
            plan_read.PlanReadError.unsupported_input => {
                try stderr.print("Unsupported input: {s}\n", .{if (args.len > 0) args[0] else "<path>"});
                return .failure;
            },
            plan_read.PlanReadError.invalid_json => {
                try stderr.print("Invalid JSON in {s}\n", .{if (args.len > 0) args[0] else "<path>"});
                return .failure;
            },
            plan_read.PlanReadError.out_of_memory => {
                return .failure;
            },
        }
    };
    defer document.deinit();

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
    if (args.len > 0 and isHelpCommand(args[0])) {
        try writeServeHelp(stdout);
        return .ok;
    }

    var stdin_acquirer = stdinDirectoryAcquirer(io);
    return runServeCommandAcquired(allocator, io, args, stdout, stderr, stdin_acquirer.acquirer(), realServerRunner());
}

pub const ServerRunner = struct {
    context: *anyopaque,
    runFn: *const fn (context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, options: serve_options.ServeOptions, stdout: *std.Io.Writer, stderr: *std.Io.Writer) anyerror!ExitCode,

    pub fn run(
        self: ServerRunner,
        allocator: std.mem.Allocator,
        io: std.Io,
        options: serve_options.ServeOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
    ) anyerror!ExitCode {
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
        return serve.run(allocator, io, options, stdout, stderr);
    }
};

fn runServeCommandAcquired(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    acquirer: DirectoryAcquirer,
    runner: ServerRunner,
) !ExitCode {
    if (args.len > 0 and isHelpCommand(args[0])) {
        try writeServeHelp(stdout);
        return .ok;
    }

    var options: serve_options.ServeOptions = switch (serve_options.parseServeOptions(allocator, args)) {
        .ok => |parsed| parsed,
        .err => |cli_error| {
            try writeCliError(stderr, cli_error);
            try writeServeUsage(stderr);
            return .usage;
        },
    };
    _ = &options;
    var owns_directory = options.directory_set;
    defer if (owns_directory) allocator.free(options.directory);

    if (!options.directory_set) {
        switch (acquireServeDirectory(allocator, acquirer, stdout, stderr)) {
            .ok => |entered| {
                options.directory = entered;
                owns_directory = true;
            },
            .err => |cli_error| {
                try writeCliError(stderr, cli_error);
                try writeServeUsage(stderr);
                return .usage;
            },
        }
    }

    if (!serve_options.validateDirectory(io, options.directory)) {
        try writeCliError(stderr, .{ .not_a_directory = options.directory });
        return .usage;
    }

    return runner.run(allocator, io, options, stdout, stderr);
}

pub const DirectoryAcquireResult = union(enum) {
    ok: []const u8,
    err: errors.CliError,
};

pub const DirectoryAcquirer = struct {
    context: *anyopaque,
    isInteractiveFn: *const fn (context: *anyopaque) bool,
    readLineFn: *const fn (context: *anyopaque, allocator: std.mem.Allocator) DirectoryAcquireResult,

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
            if (trimmed.len == 0) break :blk .{ .err = .{ .missing_value = "directory" } };
            const expanded = path.expandHomePath(allocator, trimmed) catch |err| switch (err) {
                error.MissingHome => break :blk .{ .err = .{ .missing_home = "entered directory" } },
                else => break :blk .{ .err = .{ .path_error = "entered directory" } },
            };
            if (expanded.ptr == trimmed.ptr) {
                const owned = allocator.dupe(u8, expanded) catch break :blk .{ .err = .{ .path_error = "entered directory" } };
                break :blk .{ .ok = owned };
            }
            break :blk .{ .ok = expanded };
        },
        .err => |e| .{ .err = e },
    };
}

fn takeInputLine(allocator: std.mem.Allocator, reader: *std.Io.Reader) DirectoryAcquireResult {
    const maybe_line = reader.takeDelimiter('\n') catch return .{ .err = .{ .path_error = "" } };
    const line = maybe_line orelse return .{ .err = .{ .missing_value = "directory" } };
    return .{ .ok = allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r\n")) catch return .{ .err = .{ .path_error = "" } } };
}

test "interactive line reads consume the delimiter between prompts" {
    const a = std.testing.allocator;
    var reader = std.Io.Reader.fixed("7\r\n2\n\nlast");

    const readings = [_][]const u8{ "7", "2", "", "last" };
    for (readings) |expected| {
        const result = takeInputLine(a, &reader);
        switch (result) {
            .ok => |line| {
                defer a.free(line);
                try std.testing.expectEqualStrings(expected, line);
            },
            .err => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(std.meta.Tag(DirectoryAcquireResult).err, std.meta.activeTag(takeInputLine(a, &reader)));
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
    stdin_reader_storage = std.Io.File.Reader.init(.stdin(), io, &stdin_line_buffer);
    return .{
        .io = io,
        .reader = &stdin_reader_storage,
    };
}

var stdin_line_buffer: [4096]u8 = undefined;

fn writeServeUsage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("Usage: matcha serve <directory> [--host <host>] [--port <port>] [--interval <seconds>]\n");
}

pub fn writeServeHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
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
    );
}

fn normalizeRenderPaths(allocator: std.mem.Allocator, options: *RenderOptions) RenderOptionsResult {
    const expanded_input = path.expandHomePath(allocator, options.input) catch |err| {
        switch (err) {
            error.MissingHome => return RenderOptionsResult{ .err = .{ .missing_home = options.input } },
            else => return RenderOptionsResult{ .err = .{ .path_error = options.input } },
        }
    };
    const normalized_input = if (expanded_input.ptr == options.input.ptr)
        allocator.dupe(u8, expanded_input) catch return RenderOptionsResult{ .err = .{ .path_error = options.input } }
    else
        expanded_input;
    const expanded_output = path.expandHomePath(allocator, options.output) catch |err| {
        allocator.free(normalized_input);
        switch (err) {
            error.MissingHome => return RenderOptionsResult{ .err = .{ .missing_home = options.output } },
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
    options.input = normalized_input;
    options.output = normalized_output;
    return RenderOptionsResult{ .ok = options.* };
}

test "render path normalization returns owned copies for ordinary paths" {
    const allocator = std.testing.allocator;
    var options: RenderOptions = .{ .target = .plan, .input = "relative/input.json", .output = "dist/output.html" };
    const normalized = normalizeRenderPaths(allocator, &options);
    try std.testing.expect(normalized == .ok);
    defer allocator.free(options.input);
    defer allocator.free(options.output);
    try std.testing.expectEqualStrings("relative/input.json", options.input);
    try std.testing.expectEqualStrings("dist/output.html", options.output);
}

fn prepareOutputDirectory(io: std.Io, stderr: *std.Io.Writer, output: []const u8) bool {
    const output_parent = path.parentDirectory(output) orelse return true;
    std.Io.Dir.cwd().createDirPath(io, output_parent) catch |err| {
        stderr.print("Cannot create output directory {s}: {s}\n", .{
            output_parent,
            @errorName(err),
        }) catch return false;
        return false;
    };
    return true;
}

pub fn parseRenderOptions(target: render_html.RenderTarget, args: []const []const u8) RenderOptionsResult {
    var options: RenderOptions = .{
        .target = target,
        .input = render_html.defaultInput(target),
        .output = render_html.defaultOutput(target),
    };

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--input") or std.mem.eql(u8, arg, "-i")) {
            index += 1;
            options.input = readFlagValue(args, index) orelse return .{ .err = .{ .missing_value = arg } };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--input=")) {
            options.input = arg["--input=".len..];
            continue;
        }

        if (std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
            index += 1;
            options.output = readFlagValue(args, index) orelse return .{ .err = .{ .missing_value = arg } };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--output=")) {
            options.output = arg["--output=".len..];
            continue;
        }

        return .{ .err = .{ .unknown_option = arg } };
    }

    return .{ .ok = options };
}

fn readFlagValue(args: []const []const u8, index: usize) ?[]const u8 {
    if (index >= args.len or std.mem.startsWith(u8, args[index], "-")) {
        return null;
    }

    return args[index];
}

fn writeCliError(writer: *std.Io.Writer, cli_error: errors.CliError) std.Io.Writer.Error!void {
    return errors.writeCliError(writer, cli_error);
}

pub fn writeHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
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
    );
}

pub fn writePlanHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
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
    );
    try writeIndentedTrimmed(writer, assets.llm_output_format.contents);
}

pub fn writeMapHelp(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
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
    );
    try writeIndentedTrimmed(writer, assets.llm_uml_output_format.contents);
}

pub fn writeUsageGuide(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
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
        \\  matcha plan read path/to/plan.html          Read a matcha-generated plan HTML back as TOON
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
        \\  Use `matcha plan read` when you need to consume an existing plan without parsing JSON or
        \\  scraping rendered HTML. The command is deterministic, offline, and writes to stdout only.
        \\
        \\Plan input format:
        \\
    );
    try writeIndentedTrimmed(writer, assets.llm_output_format.contents);
    try writer.writeAll(
        \\
        \\Map input format:
        \\
    );
    try writeIndentedTrimmed(writer, assets.llm_uml_output_format.contents);
    try writer.writeByte('\n');
}

fn writeIndentedTrimmed(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        try writer.writeAll("  ");
        try writer.writeAll(std.mem.trim(u8, line, "\r"));
        try writer.writeByte('\n');
    }
}

test "command module imports all CLI responsibility modules" {
    try std.testing.expectEqualStrings("plan.js", assets.plan_js.name);
    try std.testing.expect(path.isHomeRelative("~/sample_plan.json"));
    try std.testing.expectEqualStrings("dist/plan.html", render_html.defaultOutput(.plan));
    try std.testing.expectEqual(@as(usize, 256), render_toon.MAX_DEPTH);
}

test "root help aliases print help" {
    const aliases = [_][]const u8{ "help", "--help", "-h" };

    for (aliases) |alias| {
        var stdout_buffer: [2048]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(std.testing.allocator, &.{alias}, std.testing.io, &stdout, &stderr);
        const output = stdout_buffer[0..stdout.end];

        try std.testing.expectEqual(ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, output, "matcha plan --help") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "matcha map --help") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "Print a matcha plan as TOON to stdout") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "help, --help, -h") != null);
        try std.testing.expectEqual(@as(usize, 0), stderr.end);
    }
}

test "root version aliases print current CLI version" {
    const aliases = [_][]const u8{ "version", "--version", "-V" };

    for (aliases) |alias| {
        var stdout_buffer: [64]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(std.testing.allocator, &.{alias}, std.testing.io, &stdout, &stderr);

        try std.testing.expectEqual(ExitCode.ok, code);
        try std.testing.expectEqualStrings("matcha 0.1.0\n", stdout_buffer[0..stdout.end]);
        try std.testing.expectEqual(@as(usize, 0), stderr.end);
    }
}

test "usage includes embedded plan and map format instructions" {
    var stdout_buffer: [32768]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgs(std.testing.allocator, &.{"usage"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha usage for LLMs") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Reading plans as TOON:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Plan input format:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "  Output exactly one JSON object and nothing else.") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"heroTitle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"firstStorySummary\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"shortTitle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"workflows\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"commandsToRun\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"blockers\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Map input format:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"diagramKind\"") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "render command defaults match current CLI" {
    const plan_options = expectRenderOptions(parseRenderOptions(.plan, &.{}));
    try std.testing.expectEqual(render_html.RenderTarget.plan, plan_options.target);
    try std.testing.expectEqualStrings("examples/sample_plan.json", plan_options.input);
    try std.testing.expectEqualStrings("dist/plan.html", plan_options.output);

    const map_options = expectRenderOptions(parseRenderOptions(.map, &.{}));
    try std.testing.expectEqual(render_html.RenderTarget.map, map_options.target);
    try std.testing.expectEqualStrings("examples/sample_map.json", map_options.input);
    try std.testing.expectEqualStrings("dist/map.html", map_options.output);
}

test "render command parses separated input and output flags" {
    const plan_options = expectRenderOptions(parseRenderOptions(.plan, &.{
        "-i",
        "plans/input.json",
        "-o",
        "dist/custom-plan.html",
    }));
    try std.testing.expectEqualStrings("plans/input.json", plan_options.input);
    try std.testing.expectEqualStrings("dist/custom-plan.html", plan_options.output);

    const map_options = expectRenderOptions(parseRenderOptions(.map, &.{
        "--input",
        "maps/input.json",
        "--output",
        "dist/custom-map.html",
    }));
    try std.testing.expectEqualStrings("maps/input.json", map_options.input);
    try std.testing.expectEqualStrings("dist/custom-map.html", map_options.output);
}

test "render command parses equals-style input and output flags" {
    const plan_options = expectRenderOptions(parseRenderOptions(.plan, &.{
        "--input=plans/input.json",
        "--output=dist/custom-plan.html",
    }));
    try std.testing.expectEqualStrings("plans/input.json", plan_options.input);
    try std.testing.expectEqualStrings("dist/custom-plan.html", plan_options.output);

    const map_options = expectRenderOptions(parseRenderOptions(.map, &.{
        "--output=dist/custom-map.html",
        "--input=maps/input.json",
    }));
    try std.testing.expectEqualStrings("maps/input.json", map_options.input);
    try std.testing.expectEqualStrings("dist/custom-map.html", map_options.output);
}

test "plan read accepts raw JSON input path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/plan.json", .{tmp.dir.path.?});
    defer std.testing.allocator.free(input_path);
    try tmp.dir.writeFile("plan.json", "{\"title\":\"Raw JSON Plan\",\"schemaVersion\":1}\n");

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "read", input_path }, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "title: Raw JSON Plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "schemaVersion: 1") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "plan read accepts generated plan HTML input path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/plan.html", .{tmp.dir.path.?});
    defer std.testing.allocator.free(input_path);
    try tmp.dir.writeFile("plan.html",
        \\<html><body>
        \\  <script type="application/json" id="plan-data">
        \\    {"title":"HTML Fixture","schemaVersion":1}
        \\  </script>
        \\</body></html>
    );

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "read", input_path }, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "title: HTML Fixture") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "schemaVersion: 1") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "plan read rejects missing and extra arguments with usage" {
    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const missing_arg_code = try runArgs(std.testing.allocator, &.{ "plan", "read" }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, missing_arg_code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha plan read <path>") != null);

    stdout.end = 0;
    stderr.end = 0;
    const extra_arg_code = try runArgs(
        &.{ "plan", "read", "one.json", "two.json" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, extra_arg_code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha plan read <path>") != null);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "plan read rejects unsupported non-json non-plan-html input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/unsupported.txt", .{tmp.dir.path.?});
    defer std.testing.allocator.free(input_path);
    try tmp.dir.writeFile("unsupported.txt", "this is not json or plan html");

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "read", input_path }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unsupported input:") != null);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "plan read rejects flag-like arguments" {
    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "read", "--output", "ignored.md" }, std.testing.io, &stdout, &stderr);

    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha plan read <path>") != null);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "plan read fixture output is stable and stdout-only" {
    const allocator = std.testing.allocator;

    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);

    const sample_plan_path = try std.fmt.allocPrint(allocator, "{s}/examples/sample_plan.json", .{cwd});
    defer allocator.free(sample_plan_path);

    const expected_path = try std.fmt.allocPrint(allocator, "{s}/testdata/sample_plan.toon", .{cwd});
    defer allocator.free(expected_path);

    const expected_toon = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        expected_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(expected_toon);

    const plan_contents = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        sample_plan_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(plan_contents);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/sample_plan.json", .{tmp.sub_path});
    defer allocator.free(input_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample_plan.json", .data = plan_contents });

    var start_count: usize = 0;
    var initial_entry_iterator = tmp.dir.iterate();
    while (try initial_entry_iterator.next(std.testing.io)) |_| {
        start_count += 1;
    }

    var stdout_buffer: [262144]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    try std.testing.expect(expected_toon.len < stdout_buffer.len);

    const first_code = try runArgs(std.testing.allocator, &.{ "plan", "read", input_path }, std.testing.io, &stdout, &stderr);
    const first_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, first_code);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
    try std.testing.expectEqualStrings(expected_toon, first_output);

    stdout.end = 0;
    stderr.end = 0;
    const second_code = try runArgs(std.testing.allocator, &.{ "plan", "read", input_path }, std.testing.io, &stdout, &stderr);
    const second_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, second_code);
    try std.testing.expectEqualStrings(first_output, second_output);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    var final_entry_iterator = tmp.dir.iterate();
    var final_count: usize = 0;
    while (try final_entry_iterator.next(std.testing.io)) |_| {
        final_count += 1;
    }

    try std.testing.expectEqual(start_count, final_count);
}

test "render command rejects missing flag values" {
    try expectMissingValue("-i", parseRenderOptions(.plan, &.{"-i"}));
    try expectMissingValue("--input", parseRenderOptions(.plan, &.{ "--input", "--output", "dist/plan.html" }));
    try expectMissingValue("-o", parseRenderOptions(.map, &.{"-o"}));
    try expectMissingValue("--output", parseRenderOptions(.map, &.{ "--output", "-i", "sample_map.json" }));
}

test "render command rejects unknown options" {
    try expectUnknownOption("--theme", parseRenderOptions(.plan, &.{ "--theme", "dracula" }));
    try expectUnknownOption("sample_map.json", parseRenderOptions(.map, &.{"sample_map.json"}));
}

test "runArgs reports render option errors to stderr" {
    var stdout_buffer: [2048]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "--wat" }, std.testing.io, &stdout, &stderr);

    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option: --wat") != null);
}

test "render command help aliases print subcommand help" {
    var stdout_buffer: [32768]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const plan_code = try runArgs(std.testing.allocator, &.{ "plan", "--help" }, std.testing.io, &stdout, &stderr);
    const plan_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, plan_code);
    try std.testing.expect(std.mem.indexOf(u8, plan_output, "matcha plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_output, "Plan input format:") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_output, "Print a matcha plan as TOON to stdout") != null);

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    const map_code = try runArgs(std.testing.allocator, &.{ "map", "-h" }, std.testing.io, &stdout, &stderr);
    const map_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, map_code);
    try std.testing.expect(std.mem.indexOf(u8, map_output, "matcha map") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_output, "Map input format:") != null);
}

test "unknown root command prints help then error and exits non-zero" {
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"nope"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];
    const error_output = stderr_buffer[0..stderr.end];

    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Commands:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "usage            Explain CLI usage and input formats for LLMs") != null);
    try std.testing.expect(std.mem.indexOf(u8, error_output, "Unknown command: nope") != null);
}

test "runArgs validates input file JSON before writing output" {
    const work_dir = "/tmp/matcha-zig-e2s4";
    const valid_input = "/tmp/matcha-zig-e2s4/valid.json";
    const output_path = "/tmp/matcha-zig-e2s4/nested/plan.html";

    defer std.fs.cwd().deleteTree(work_dir) catch {};
    std.fs.cwd().deleteTree(work_dir) catch {};
    try std.fs.cwd().makePath(work_dir);

    var input_file = try std.fs.cwd().createFile(valid_input, .{ .truncate = true });
    defer input_file.close();
    try input_file.writeAll("{}");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "--input", valid_input, "--output", output_path }, std.testing.io, &stdout, &stderr);

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Wrote " ++ output_path) != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "runArgs reports missing input files as user-facing errors" {
    const missing_input = "/tmp/matcha-zig-e2s4/missing.json";
    const output_path = "/tmp/matcha-zig-e2s4/output.html";

    defer std.fs.cwd().deleteTree("/tmp/matcha-zig-e2s4") catch {};
    try std.fs.cwd().makePath("/tmp/matcha-zig-e2s4");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "--input", missing_input, "--output", output_path }, std.testing.io, &stdout, &stderr);

    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Cannot read ") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], missing_input) != null);
}

test "runArgs reports invalid JSON as user-facing errors" {
    const work_dir = "/tmp/matcha-zig-e2s4";
    const invalid_input = "/tmp/matcha-zig-e2s4/invalid.json";
    const output_path = "/tmp/matcha-zig-e2s4/invalid-output.html";

    defer std.fs.cwd().deleteTree(work_dir) catch {};
    std.fs.cwd().deleteTree(work_dir) catch {};
    try std.fs.cwd().makePath(work_dir);

    var input_file = try std.fs.cwd().createFile(invalid_input, .{ .truncate = true });
    defer input_file.close();
    try input_file.writeAll("not json");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "plan", "--input", invalid_input, "--output", output_path }, std.testing.io, &stdout, &stderr);

    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Invalid JSON in ") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], invalid_input) != null);
}

test "runArgs uses default plan path contract in temporary working directory" {
    const allocator = std.testing.allocator;

    const original_cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(original_cwd);

    const sample_plan_path = try std.fmt.allocPrint(allocator, "{s}/examples/sample_plan.json", .{original_cwd});
    defer allocator.free(sample_plan_path);
    const sample_plan = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        sample_plan_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(sample_plan);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}", .{tmp.dir.path.?});
    defer allocator.free(tmp_path);

    try tmp.dir.createDirPath(std.testing.io, "examples");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "examples/sample_plan.json", .data = sample_plan });
    defer _ = std.Io.chdir(original_cwd) catch {};
    try std.Io.chdir(tmp_path);

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [64]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"plan"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Wrote dist/plan.html") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    var file = try std.Io.Dir.cwd().openFile("dist/plan.html", .{});
    defer file.close();
    const html = try file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<title>SwiftUI Calculator Implementation Plan</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"plan-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.PLAN_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-plan-theme") != null);
}

test "runArgs uses default map path contract in temporary working directory" {
    const allocator = std.testing.allocator;

    const original_cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(original_cwd);

    const sample_map_path = try std.fmt.allocPrint(allocator, "{s}/examples/sample_map.json", .{original_cwd});
    defer allocator.free(sample_map_path);
    const sample_map = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        sample_map_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(sample_map);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}", .{tmp.dir.path.?});
    defer allocator.free(tmp_path);

    try tmp.dir.createDirPath(std.testing.io, "examples");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "examples/sample_map.json", .data = sample_map });
    defer _ = std.Io.chdir(original_cwd) catch {};
    try std.Io.chdir(tmp_path);

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [64]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"map"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Wrote dist/map.html") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    var file = try std.Io.Dir.cwd().openFile("dist/map.html", .{});
    defer file.close();
    const html = try file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<title>Matcha Plan And Map Renderer</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"map-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.MAP_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-map-theme") != null);
}

test "runArgs explicit input/output paths for plan and map write expected HTML markers" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = tmp.dir.path.?;
    const plan_input = try std.fmt.allocPrint(allocator, "{s}/plan-input.json", .{root});
    defer allocator.free(plan_input);
    const plan_output = try std.fmt.allocPrint(allocator, "{s}/nested/plan-output.html", .{root});
    defer allocator.free(plan_output);
    const map_input = try std.fmt.allocPrint(allocator, "{s}/map-input.json", .{root});
    defer allocator.free(map_input);
    const map_output = try std.fmt.allocPrint(allocator, "{s}/nested/map-output.html", .{root});
    defer allocator.free(map_output);

    const plan_input_file = try tmp.dir.createFile("plan-input.json", .{ .truncate = true });
    defer plan_input_file.close();
    try plan_input_file.writeAll("{\"title\":\"Plan Explicit Fixture\",\"schemaVersion\":1}\n");

    const map_input_file = try tmp.dir.createFile("map-input.json", .{ .truncate = true });
    defer map_input_file.close();
    try map_input_file.writeAll("{\"title\":\"Map Explicit Fixture\",\"schemaVersion\":1,\"diagramKind\":\"mixed\"}\n");

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [64]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const plan_code = try runArgs(std.testing.allocator, &.{ "plan", "--input", plan_input, "--output", plan_output }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.ok, plan_code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Wrote " ++ plan_output) != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    const plan_file = try std.Io.Dir.openFileAbsolute(std.testing.io, plan_output, .{});
    defer plan_file.close();
    const plan_html = try plan_file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(plan_html);
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "<title>Plan Explicit Fixture</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "id=\"sidebar\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "window.PLAN_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "matcha-plan-theme") != null);

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    const map_code = try runArgs(std.testing.allocator, &.{ "map", "--input", map_input, "--output", map_output }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.ok, map_code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Wrote " ++ map_output) != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    const map_file = try std.Io.Dir.openFileAbsolute(std.testing.io, map_output, .{});
    defer map_file.close();
    const map_html = try map_file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(map_html);
    try std.testing.expect(std.mem.indexOf(u8, map_html, "<title>Map Explicit Fixture</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_html, "id=\"map-root\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_html, "window.MAP_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_html, "matcha-map-theme") != null);
}

test "serve --help prints subcommand help" {
    var stdout_buffer: [8192]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", "--help" }, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha serve") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Usage:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--host") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--port") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--interval") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "27004") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "default: 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "plan-data") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "map-data") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "0.0.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "127.0.0.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "read-only") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Ungrouped") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "serve -h alias prints subcommand help" {
    var stdout_buffer: [8192]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", "-h" }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "matcha serve") != null);
}

test "serve accepts a real directory and reports validation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{tmp.dir.path.?},
        &stdout,
        &stderr,
        nonInteractiveAcquirer().acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expect(runner.last_options.?.directory_set);
    try std.testing.expectEqualStrings(tmp.dir.path.?, runner.last_options.?.directory);
}

test "serve rejects a missing directory with usage in non-interactive mode" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = nonInteractiveAcquirer();
    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Missing value for directory") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(!harness.readLineCalled());
    try std.testing.expect(runner.last_options == null);
}

test "serve non-interactive missing directory returns usage without reading input" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = nonInteractiveAcquirer();
    harness.line = "should-not-be-read";
    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(!harness.readLineCalled());
}

test "serve prompts interactively and accepts a valid entered directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.line = try std.testing.allocator.dupe(u8, tmp.dir.path.?);
    defer std.testing.allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(harness.readLineCalled());
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Directory to serve:") != null);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expectEqualStrings(tmp.dir.path.?, runner.last_options.?.directory);
}

test "serve prompted path supports home expansion" {
    const allocator = std.testing.allocator;
    const home = path.expandHomePath(allocator, "~") catch return;
    defer allocator.free(home);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(allocator);
    defer harness.deinit(allocator);

    const tmp_name = try std.fs.path.basename(allocator, tmp.dir.path.?);
    defer allocator.free(tmp_name);
    const prompted_path = try std.fmt.allocPrint(allocator, "~/{s}", .{tmp_name});
    defer allocator.free(prompted_path);

    const home_target = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ home, tmp_name });
    defer allocator.free(home_target);
    std.fs.cwd().deletePath(home_target) catch {};
    defer std.fs.cwd().deletePath(home_target) catch {};
    try std.fs.cwd().makePath(home_target);
    defer std.fs.cwd().deletePath(home_target) catch {};

    harness.line = try allocator.dupe(u8, prompted_path);
    defer allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expectEqualStrings(home_target, runner.last_options.?.directory);
}

test "serve interactive empty response fails without re-prompting" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.line = try std.testing.allocator.dupe(u8, "");
    defer std.testing.allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(harness.readLineCalled());
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Missing value for directory") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null);
}

test "serve interactive end-of-file fails without re-prompting" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.end_of_file = true;

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(harness.readLineCalled());
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Missing value for directory") != null);
}

test "serve interactive invalid entered directory fails with not a directory" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.line = try std.testing.allocator.dupe(u8, "/tmp/matcha-interactive-nonexistent-xyz");
    defer std.testing.allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Not a directory:") != null);
}

test "serve explicit directory never triggers a prompt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = nonInteractiveAcquirer();
    harness.line = "should-not-be-read";
    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{tmp.dir.path.?},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(!harness.readLineCalled());
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expectEqualStrings(tmp.dir.path.?, runner.last_options.?.directory);
}

const FakeDirectoryAcquirer = struct {
    interactive: bool,
    line: ?[]const u8 = null,
    end_of_file: bool = false,
    read_line_called: bool = false,

    fn isInteractiveImpl(context: *anyopaque) bool {
        const self: *FakeDirectoryAcquirer = @ptrCast(@alignCast(context));
        return self.interactive;
    }

    fn readLineImpl(context: *anyopaque, allocator: std.mem.Allocator) DirectoryAcquireResult {
        const self: *FakeDirectoryAcquirer = @ptrCast(@alignCast(context));
        self.read_line_called = true;
        if (self.end_of_file) return .{ .err = .{ .missing_value = "directory" } };
        if (self.line) |line| return .{ .ok = allocator.dupe(u8, line) catch return .{ .err = .{ .path_error = "" } } };
        return .{ .err = .{ .missing_value = "directory" } };
    }

    fn acquirer(self: *FakeDirectoryAcquirer) DirectoryAcquirer {
        return .{
            .context = @ptrCast(self),
            .isInteractiveFn = FakeDirectoryAcquirer.isInteractiveImpl,
            .readLineFn = FakeDirectoryAcquirer.readLineImpl,
        };
    }

    fn readLineCalled(self: *FakeDirectoryAcquirer) bool {
        return self.read_line_called;
    }

    fn deinit(self: *FakeDirectoryAcquirer, allocator: std.mem.Allocator) void {
        if (self.line) |line| allocator.free(line);
    }
};

fn nonInteractiveAcquirer() FakeDirectoryAcquirer {
    return .{ .interactive = false };
}

fn interactiveAcquirer(_: std.mem.Allocator) FakeDirectoryAcquirer {
    return .{ .interactive = true };
}

const FakeServerRunner = struct {
    last_options: ?serve_options.ServeOptions = null,
    last_stdout: ?*std.Io.Writer = null,
    last_stderr: ?*std.Io.Writer = null,
    exit_code: ExitCode = .ok,

    fn run(
        context: *anyopaque,
        io: std.Io,
        options: serve_options.ServeOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
    ) anyerror!ExitCode {
        _ = io;
        const self: *FakeServerRunner = @ptrCast(@alignCast(context));
        self.last_options = options;
        self.last_stdout = stdout;
        self.last_stderr = stderr;
        return self.exit_code;
    }

    fn runner(self: *FakeServerRunner) ServerRunner {
        return .{
            .context = @ptrCast(self),
            .runFn = FakeServerRunner.run,
        };
    }
};

test "serve rejects an invalid directory with not a directory error" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", "/tmp/matcha-nonexistent-xyz-12345" }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Not a directory:") != null);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "serve rejects extra positional arguments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", tmp.dir.path.?, "/extra" }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unexpected argument:") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null);
}

test "serve rejects invalid port" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", "--port", "abc", tmp.dir.path.? }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Invalid port:") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null);
}

test "serve rejects invalid interval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", "--interval", "0", tmp.dir.path.? }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Invalid interval:") != null);
}

test "serve rejects unknown flag" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", "--theme", "dracula", tmp.dir.path.? }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option:") != null);
}

test "serve rejects a file path as directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/not-a-dir.txt", .{tmp.dir.path.?});
    defer std.testing.allocator.free(file_path);
    try tmp.dir.writeFile("not-a-dir.txt", "data");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{ "serve", file_path }, std.testing.io, &stdout, &stderr);
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Not a directory:") != null);
}

test "root help mentions serve command" {
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"help"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "serve            Serve generated Matcha HTML artifacts on the local network") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha serve --help") != null);
}

test "existing plan and map behavior unchanged by serve addition" {
    {
        var stdout_buffer: [64]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(std.testing.allocator, &.{"version"}, std.testing.io, &stdout, &stderr);
        try std.testing.expectEqual(ExitCode.ok, code);
        try std.testing.expectEqualStrings("matcha 0.1.0\n", stdout_buffer[0..stdout.end]);
    }

    {
        var stdout_buffer: [4096]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(std.testing.allocator, &.{ "plan", "--wat" }, std.testing.io, &stdout, &stderr);
        try std.testing.expectEqual(ExitCode.usage, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option: --wat") != null);
    }

    {
        var stdout_buffer: [4096]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(std.testing.allocator, &.{ "map", "--wat" }, std.testing.io, &stdout, &stderr);
        try std.testing.expectEqual(ExitCode.usage, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option: --wat") != null);
    }

    {
        var stdout_buffer: [4096]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(std.testing.allocator, &.{"nope"}, std.testing.io, &stdout, &stderr);
        try std.testing.expectEqual(ExitCode.usage, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown command: nope") != null);
    }
}

fn expectRenderOptions(result: RenderOptionsResult) RenderOptions {
    return switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
}

fn expectMissingValue(expected_flag: []const u8, result: RenderOptionsResult) !void {
    switch (result) {
        .ok => return error.ExpectedError,
        .err => |cli_error| switch (cli_error) {
            .missing_value => |flag| {
                try std.testing.expectEqualStrings(expected_flag, flag);
                return;
            },
            .unknown_option => return error.WrongError,
            else => return error.WrongError,
        },
    }
}

fn expectUnknownOption(expected_option: []const u8, result: RenderOptionsResult) !void {
    switch (result) {
        .ok => return error.ExpectedError,
        .err => |cli_error| switch (cli_error) {
            .missing_value => return error.WrongError,
            .unknown_option => |option| {
                try std.testing.expectEqualStrings(expected_option, option);
                return;
            },
            else => return error.WrongError,
        },
    }
}

test "loop CLI help, list, show, update, and verify callbacks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer std.testing.allocator.free(store_root);
    var store = try loop_store.Store.init(std.testing.allocator, std.testing.io, store_root);
    defer store.deinit();
    const state: loop_store.LoopState = .{
        .id = "6722c1a0-0001",
        .backend = .codex,
        .cwd = "/work",
        .objective = "repair the edge case",
        .started_at_ms = 100,
        .updated_at_ms = 100,
        .turns_completed = 2,
        .tokens_used = 99,
        .blocked_strikes = 0,
    };
    try store.createLoop(state);
    try store.appendTurnLog(state.id, .{ .turn = 1, .role = .worker, .backend = .codex, .outcome = .continued, .summary = "implemented core" });

    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    var code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "--help" }, std.testing.io, &stdout, &stderr, store_root);
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "matcha loop") != null);
    for ([_][]const u8{ "piped stdin", "--prompt-file", "--verifier-arg", "--reasoning-effort", "--env-file", "--path-prepend", "--log-dir", "--sandbox", "--yolo", "current ambient env", "logging failures" }) |fragment| {
        try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], fragment) != null);
    }

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "list" }, std.testing.io, &stdout, &stderr, store_root);
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "repair the edge case") != null);

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "show", state.id }, std.testing.io, &stdout, &stderr, store_root);
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "implemented core") != null);

    var strike: u8 = 1;
    while (strike <= loop_store.max_blocked_strikes) : (strike += 1) {
        stdout = .fixed(&stdout_buffer);
        stderr = .fixed(&stderr_buffer);
        code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "update", state.id, "--status", "blocked", "--summary", "blocked step" }, std.testing.io, &stdout, &stderr, store_root);
        try std.testing.expectEqual(ExitCode.ok, code);
        var loaded = try store.loadState(state.id);
        defer loaded.deinit();
        try std.testing.expectEqual(if (strike == loop_store.max_blocked_strikes) loop_store.LoopStatus.blocked else loop_store.LoopStatus.active, loaded.value.status);
        try std.testing.expectEqual(strike, loaded.value.blocked_strikes);
    }

    var loaded = try store.loadState(state.id);
    defer loaded.deinit();
    var active = loaded.value;
    active.status = .active;
    active.verify_enabled = true;
    active.blocked_strikes = 2;
    try store.saveState(active);
    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "update", state.id, "--status", "complete", "--summary", "ready" }, std.testing.io, &stdout, &stderr, store_root);
    try std.testing.expectEqual(ExitCode.ok, code);
    var verifying = try store.loadState(state.id);
    defer verifying.deinit();
    try std.testing.expectEqual(loop_store.LoopStatus.verifying, verifying.value.status);
    try std.testing.expectEqualStrings("ready", verifying.value.completion_summary.?);

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "verify", state.id, "--fail", "--reason", "missing edge test" }, std.testing.io, &stdout, &stderr, store_root);
    try std.testing.expectEqual(ExitCode.ok, code);
    var rejected = try store.loadState(state.id);
    defer rejected.deinit();
    try std.testing.expectEqual(loop_store.LoopStatus.active, rejected.value.status);
    try std.testing.expectEqual(@as(u8, 0), rejected.value.blocked_strikes);
    try std.testing.expectEqualStrings("missing edge test", rejected.value.last_verifier_feedback.?);
}

const ResumeCliFake = struct {
    allocator: std.mem.Allocator,
    store: *loop_store.Store,
    prompt: ?[]u8 = null,
    resumed: bool = false,

    fn runner(self: *ResumeCliFake) loop_backend.BackendRunner {
        return .{ .context = @ptrCast(self), .runTurnFn = ResumeCliFake.runTurn };
    }

    fn deinit(self: *ResumeCliFake) void {
        if (self.prompt) |value| self.allocator.free(value);
    }

    fn runTurn(context: *anyopaque, request: loop_backend.TurnRequest) anyerror!loop_backend.TurnExecutionResult {
        const self: *ResumeCliFake = @ptrCast(@alignCast(context));
        self.prompt = try self.allocator.dupe(u8, request.prompt);
        for (request.argv) |arg| if (std.mem.eql(u8, arg, "resume")) {
            self.resumed = true;
        };
        var loaded = try self.store.loadState(request.loop_id);
        defer loaded.deinit();
        var state = loaded.value;
        state.status = .complete;
        state.completion_summary = "CLI fake completed.";
        try std.testing.expectEqualStrings(state.backend_bin orelse @tagName(state.backend), request.argv[0]);
        try self.store.saveState(state);
        return .{
            .allocator = self.allocator,
            .exit_code = 0,
            .session_id = try self.allocator.dupe(u8, "saved-session"),
            .tokens_used = 1,
            .last_assistant_text = try self.allocator.dupe(u8, "complete"),
            .stderr_tail = try self.allocator.dupe(u8, ""),
            .was_interrupted = false,
        };
    }
};

test "loop resume CLI accepts last and injects the changed objective" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(store_root);
    var store = try loop_store.Store.init(allocator, std.testing.io, store_root);
    defer store.deinit();
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const state: loop_store.LoopState = .{
        .id = "6722c1a0-0002",
        .status = .paused,
        .backend = .codex,
        .cwd = cwd,
        .objective = "old objective",
        .worker_session_id = "saved-session",
        .started_at_ms = 100,
        .updated_at_ms = 100,
        .blocked_strikes = 2,
    };
    try store.createLoop(state);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var fake = ResumeCliFake{ .allocator = allocator, .store = &store };
    defer fake.deinit();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgsRuntime(std.testing.allocator, &.{ "loop", "resume", "--last", "--objective", "updated objective" }, std.testing.io, &stdout, &stderr, store_root, &env, fake.runner());
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(fake.resumed);
    try std.testing.expect(std.mem.indexOf(u8, fake.prompt.?, "updated objective") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.prompt.?, "objective was updated by the user") != null);
    var after = try store.loadState(state.id);
    defer after.deinit();
    try std.testing.expectEqualStrings("updated objective", after.value.objective);
    try std.testing.expectEqual(@as(u8, 0), after.value.blocked_strikes);
    try std.testing.expect(!after.value.objective_update_pending);
}

test "loop resume CLI accepts an explicit loop id" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(store_root);
    var store = try loop_store.Store.init(allocator, std.testing.io, store_root);
    defer store.deinit();
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const state: loop_store.LoopState = .{
        .id = "6722c1a0-0003",
        .status = .paused,
        .backend = .codex,
        .cwd = cwd,
        .objective = "resume by ID",
        .worker_session_id = "saved-session",
        .started_at_ms = 100,
        .updated_at_ms = 100,
    };
    try store.createLoop(state);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var fake = ResumeCliFake{ .allocator = allocator, .store = &store };
    defer fake.deinit();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgsRuntime(std.testing.allocator, &.{ "loop", "resume", state.id }, std.testing.io, &stdout, &stderr, store_root, &env, fake.runner());
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(fake.resumed);
}

test "etiquette codex hook delivers startup once per direct session" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project with spaces/etiquette");
    try tmp.dir.createDirPath(io, "empty project");
    try tmp.dir.writeFile(io, .{ .sub_path = "project with spaces/etiquette/10-build.md", .data = "Build \"cleanly\".\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project with spaces/etiquette/20-style.md", .data = "Use short lines.\n" });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project with spaces" });
    defer a.free(project);
    const empty_project = try std.fs.path.join(a, &.{ repo, relative_root, "empty project" });
    defer a.free(empty_project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const event = struct {
        const Fixture = struct {
            session_id: []const u8,
            transcript_path: ?[]const u8 = null,
            cwd: []const u8,
            hook_event_name: []const u8,
            model: []const u8 = "gpt-5",
            source: []const u8,
            permission_mode: []const u8 = "default",
        };

        fn make(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8, name: []const u8, source: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Fixture{
                .session_id = session_id,
                .cwd = cwd,
                .hook_event_name = name,
                .source = source,
            }, .{});
        }
    }.make;

    const start_a = try event(a, "session-a", project, "SessionStart", "startup");
    defer a.free(start_a);
    var first = try runCodexHook(io, &env, state_root, config_path, start_a);
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    var first_json = try std.json.parseFromSlice(std.json.Value, a, first.stdout.written(), .{});
    defer first_json.deinit();
    const first_output = first_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", first_output.get("hookEventName").?.string);
    const context = first_output.get("additionalContext").?.string;
    try std.testing.expect(std.mem.startsWith(u8, context, "Follow all project etiquette below throughout this session."));
    const build_index = std.mem.indexOf(u8, context, "## 10-build.md").?;
    const style_index = std.mem.indexOf(u8, context, "## 20-style.md").?;
    try std.testing.expect(build_index < style_index);
    try std.testing.expect(std.mem.indexOf(u8, context, "Build \"cleanly\".") != null);

    const state_path = try @import("etiquette/etiquette_hooks.zig").statePathAlloc(a, state_root, "codex", "session-a");
    defer a.free(state_path);
    const first_state = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(first_state);

    var duplicate = try runCodexHook(io, &env, state_root, config_path, start_a);
    defer duplicate.deinit();
    try std.testing.expectEqual(ExitCode.ok, duplicate.code);
    try std.testing.expectEqual(@as(usize, 0), duplicate.stdout.written().len);

    const resume_a = try event(a, "session-a", project, "SessionStart", "resume");
    defer a.free(resume_a);
    var resumed = try runCodexHook(io, &env, state_root, config_path, resume_a);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const resumed_state = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(resumed_state);
    try std.testing.expectEqualStrings(first_state, resumed_state);

    const start_b = try event(a, "session-b", project, "SessionStart", "startup");
    defer a.free(start_b);
    var second = try runCodexHook(io, &env, state_root, config_path, start_b);
    defer second.deinit();
    try std.testing.expect(second.stdout.written().len > 0);

    const start_empty = try event(a, "session-empty", empty_project, "SessionStart", "startup");
    defer a.free(start_empty);
    var empty = try runCodexHook(io, &env, state_root, config_path, start_empty);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.stdout.written().len);
    const empty_state_path = try @import("etiquette/etiquette_hooks.zig").statePathAlloc(a, state_root, "codex", "session-empty");
    defer a.free(empty_state_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, empty_state_path, .{}));

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const start_managed = try event(a, "session-managed", project, "SessionStart", "startup");
    defer a.free(start_managed);
    var managed = try runCodexHook(io, &managed_env, state_root, config_path, start_managed);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_state_path = try @import("etiquette/etiquette_hooks.zig").statePathAlloc(a, state_root, "codex", "session-managed");
    defer a.free(managed_state_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, managed_state_path, .{}));

    var malformed = try runCodexHook(io, &env, state_root, config_path, "{");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.ok, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event") != null);

    const stop_event = try event(a, "session-a", project, "Stop", "startup");
    defer a.free(stop_event);
    var irrelevant = try runCodexHook(io, &env, state_root, config_path, stop_event);
    defer irrelevant.deinit();
    try std.testing.expectEqual(@as(usize, 0), irrelevant.stdout.written().len);
    try std.testing.expectEqual(@as(usize, 0), irrelevant.stderr.written().len);
}

test "etiquette codex hook reminds on sixth prompt and dedupes turn IDs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/etiquette/10-rules.md", .data = "Keep it simple.\n" });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const events = struct {
        const Start = struct {
            session_id: []const u8,
            cwd: []const u8,
            hook_event_name: []const u8 = "SessionStart",
            model: []const u8 = "gpt-5",
            source: []const u8 = "startup",
            permission_mode: []const u8 = "default",
        };
        const Prompt = struct {
            session_id: []const u8,
            cwd: []const u8,
            hook_event_name: []const u8 = "UserPromptSubmit",
            model: []const u8 = "gpt-5",
            permission_mode: []const u8 = "default",
            turn_id: []const u8,
            prompt: []const u8 = "same text every time",
        };

        fn start(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
            }, .{});
        }

        fn stop(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
                .hook_event_name = "Stop",
            }, .{});
        }

        fn resumeSession(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
                .source = "resume",
            }, .{});
        }

        fn prompt(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8, turn_id: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Prompt{
                .session_id = session_id,
                .cwd = cwd,
                .turn_id = turn_id,
            }, .{});
        }
    };

    const start_a = try events.start(a, "session-a", project);
    defer a.free(start_a);
    var first = try runCodexHook(io, &env, state_root, config_path, start_a);
    defer first.deinit();
    try std.testing.expect(first.stdout.written().len > 0);

    var turn: u32 = 1;
    while (turn <= 5) : (turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "turn-{d}", .{turn});
        defer a.free(turn_id);
        const input = try events.prompt(a, "session-a", project, turn_id);
        defer a.free(input);
        var hook_run = try runCodexHook(io, &env, state_root, config_path, input);
        defer hook_run.deinit();
        try std.testing.expectEqual(ExitCode.ok, hook_run.code);
        try std.testing.expectEqual(@as(usize, 0), hook_run.stdout.written().len);
    }

    const stop_event = try events.stop(a, "session-a", project);
    defer a.free(stop_event);
    var stopped = try runCodexHook(io, &env, state_root, config_path, stop_event);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);

    const resume_a = try events.resumeSession(a, "session-a", project);
    defer a.free(resume_a);
    var resumed = try runCodexHook(io, &env, state_root, config_path, resume_a);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);

    const turn_six = try events.prompt(a, "session-a", project, "turn-6");
    defer a.free(turn_six);
    var sixth = try runCodexHook(io, &env, state_root, config_path, turn_six);
    defer sixth.deinit();
    var sixth_json = try std.json.parseFromSlice(std.json.Value, a, sixth.stdout.written(), .{});
    defer sixth_json.deinit();
    const sixth_output = sixth_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("UserPromptSubmit", sixth_output.get("hookEventName").?.string);
    try std.testing.expectEqualStrings(etiquette.reminder_sentence, sixth_output.get("additionalContext").?.string);

    var duplicate = try runCodexHook(io, &env, state_root, config_path, turn_six);
    defer duplicate.deinit();
    try std.testing.expectEqual(@as(usize, 0), duplicate.stdout.written().len);

    turn = 7;
    while (turn <= 10) : (turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "turn-{d}", .{turn});
        defer a.free(turn_id);
        const input = try events.prompt(a, "session-a", project, turn_id);
        defer a.free(input);
        var hook_run = try runCodexHook(io, &env, state_root, config_path, input);
        defer hook_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), hook_run.stdout.written().len);
    }
    const turn_eleven = try events.prompt(a, "session-a", project, "turn-11");
    defer a.free(turn_eleven);
    var eleventh = try runCodexHook(io, &env, state_root, config_path, turn_eleven);
    defer eleventh.deinit();
    try std.testing.expect(eleventh.stdout.written().len > 0);

    const hooks = @import("etiquette/etiquette_hooks.zig");
    const state_a_path = try hooks.statePathAlloc(a, state_root, "codex", "session-a");
    defer a.free(state_a_path);
    const state_a_bytes = try std.Io.Dir.cwd().readFileAlloc(io, state_a_path, a, .limited(16 * 1024));
    defer a.free(state_a_bytes);
    try std.testing.expect(std.mem.indexOf(u8, state_a_bytes, "same text every time") == null);
    try std.testing.expect(std.mem.indexOf(u8, state_a_bytes, "Keep it simple.") == null);
    var state_a = try std.json.parseFromSlice(hooks.SessionState, a, state_a_bytes, .{ .allocate = .alloc_always });
    defer state_a.deinit();
    try std.testing.expectEqual(@as(u32, 11), state_a.value.submissions);
    try std.testing.expectEqualStrings("turn-11", state_a.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 5), state_a.value.interval);

    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    const start_b = try events.start(a, "session-b", project);
    defer a.free(start_b);
    var second = try runCodexHook(io, &env, state_root, config_path, start_b);
    defer second.deinit();
    try std.testing.expect(second.stdout.written().len > 0);

    var b_turn: u32 = 1;
    while (b_turn <= 2) : (b_turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "b-turn-{d}", .{b_turn});
        defer a.free(turn_id);
        const input = try events.prompt(a, "session-b", project, turn_id);
        defer a.free(input);
        var hook_run = try runCodexHook(io, &env, state_root, config_path, input);
        defer hook_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), hook_run.stdout.written().len);
    }
    const b_third = try events.prompt(a, "session-b", project, "b-turn-3");
    defer a.free(b_third);
    var b_third_run = try runCodexHook(io, &env, state_root, config_path, b_third);
    defer b_third_run.deinit();
    try std.testing.expect(b_third_run.stdout.written().len > 0);

    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });
    const b_fourth = try events.prompt(a, "session-b", project, "b-turn-4");
    defer a.free(b_fourth);
    var b_fourth_run = try runCodexHook(io, &env, state_root, config_path, b_fourth);
    defer b_fourth_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), b_fourth_run.stdout.written().len);
    const b_fifth = try events.prompt(a, "session-b", project, "b-turn-5");
    defer a.free(b_fifth);
    var b_fifth_run = try runCodexHook(io, &env, state_root, config_path, b_fifth);
    defer b_fifth_run.deinit();
    try std.testing.expect(b_fifth_run.stdout.written().len > 0);

    const a_twelve = try events.prompt(a, "session-a", project, "turn-12");
    defer a.free(a_twelve);
    var a_twelve_run = try runCodexHook(io, &env, state_root, config_path, a_twelve);
    defer a_twelve_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), a_twelve_run.stdout.written().len);
    const b_sixth = try events.prompt(a, "session-b", project, "b-turn-6");
    defer a.free(b_sixth);
    var b_sixth_run = try runCodexHook(io, &env, state_root, config_path, b_sixth);
    defer b_sixth_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), b_sixth_run.stdout.written().len);
    const a_thirteen = try events.prompt(a, "session-a", project, "turn-13");
    defer a.free(a_thirteen);
    var a_thirteen_run = try runCodexHook(io, &env, state_root, config_path, a_thirteen);
    defer a_thirteen_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), a_thirteen_run.stdout.written().len);

    const state_b_path = try hooks.statePathAlloc(a, state_root, "codex", "session-b");
    defer a.free(state_b_path);
    const state_b_bytes = try std.Io.Dir.cwd().readFileAlloc(io, state_b_path, a, .limited(16 * 1024));
    defer a.free(state_b_bytes);
    var state_b = try std.json.parseFromSlice(hooks.SessionState, a, state_b_bytes, .{ .allocate = .alloc_always });
    defer state_b.deinit();
    try std.testing.expectEqual(@as(u32, 6), state_b.value.submissions);
    try std.testing.expectEqualStrings("b-turn-6", state_b.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 2), state_b.value.interval);

    const state_a_final_bytes = try std.Io.Dir.cwd().readFileAlloc(io, state_a_path, a, .limited(16 * 1024));
    defer a.free(state_a_final_bytes);
    var state_a_final = try std.json.parseFromSlice(hooks.SessionState, a, state_a_final_bytes, .{ .allocate = .alloc_always });
    defer state_a_final.deinit();
    try std.testing.expectEqual(@as(u32, 13), state_a_final.value.submissions);

    const unknown_prompt = try events.prompt(a, "session-unknown", project, "turn-1");
    defer a.free(unknown_prompt);
    var unknown = try runCodexHook(io, &env, state_root, config_path, unknown_prompt);
    defer unknown.deinit();
    try std.testing.expectEqual(@as(usize, 0), unknown.stdout.written().len);
    const unknown_state_path = try hooks.statePathAlloc(a, state_root, "codex", "session-unknown");
    defer a.free(unknown_state_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, unknown_state_path, .{}));

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_prompt = try events.prompt(a, "session-managed", project, "managed-turn-1");
    defer a.free(managed_prompt);
    var managed = try runCodexHook(io, &managed_env, state_root, config_path, managed_prompt);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_state_path = try hooks.statePathAlloc(a, state_root, "codex", "session-managed");
    defer a.free(managed_state_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, managed_state_path, .{}));
}

test "etiquette droid hook preserves lifecycle identity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project with spaces/etiquette");
    try tmp.dir.createDirPath(io, "empty project");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project with spaces/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project with spaces" });
    defer a.free(project);
    const empty_project = try std.fs.path.join(a, &.{ repo, relative_root, "empty project" });
    defer a.free(empty_project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const events = struct {
        const DroidSession = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "SessionStart",
            source: []const u8,
            previous_session_id: ?[]const u8 = null,
            calling_session_id: ?[]const u8 = null,
        };
        const DroidStop = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "Stop",
            stop_hook_active: bool = false,
            tool_execution_count: u32 = 1,
            elapsed_time: u32 = 20,
        };
        const CodexStart = struct {
            session_id: []const u8,
            cwd: []const u8,
            hook_event_name: []const u8 = "SessionStart",
            model: []const u8 = "gpt-5",
            source: []const u8 = "startup",
            permission_mode: []const u8 = "default",
        };

        fn droidSession(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            source: []const u8,
            previous_session_id: ?[]const u8,
            calling_session_id: ?[]const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, DroidSession{
                .session_id = session_id,
                .cwd = cwd,
                .source = source,
                .previous_session_id = previous_session_id,
                .calling_session_id = calling_session_id,
            }, .{});
        }

        fn droidStop(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, DroidStop{
                .session_id = session_id,
                .cwd = cwd,
            }, .{});
        }

        fn codexStart(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, CodexStart{
                .session_id = session_id,
                .cwd = cwd,
            }, .{});
        }
    };

    const hooks = @import("etiquette/etiquette_hooks.zig");
    const startup = try events.droidSession(a, "session-parent", project, "startup", null, null);
    defer a.free(startup);
    var first = try runDroidHook(io, &env, state_root, config_path, startup);
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    var first_json = try std.json.parseFromSlice(std.json.Value, a, first.stdout.written(), .{});
    defer first_json.deinit();
    const first_output = first_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", first_output.get("hookEventName").?.string);
    try std.testing.expect(std.mem.indexOf(u8, first_output.get("additionalContext").?.string, "Follow project rules.") != null);

    var store = try hooks.StateStore.init(a, io, state_root);
    defer store.deinit();
    try std.testing.expectEqual(hooks.SubmitResult.none, try store.submit(hooks.harness_droid, "session-parent", "turn-1"));
    try std.testing.expectEqual(hooks.SubmitResult.none, try store.submit(hooks.harness_droid, "session-parent", "turn-2"));
    try std.testing.expectEqual(hooks.SubmitResult.none, try store.submit(hooks.harness_droid, "session-parent", "turn-3"));

    const parent_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-parent");
    defer a.free(parent_path);
    const parent_before = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, a, .limited(16 * 1024));
    defer a.free(parent_before);

    const resume_event = try events.droidSession(a, "session-parent", project, "resume", null, null);
    defer a.free(resume_event);
    var resumed = try runDroidHook(io, &env, state_root, config_path, resume_event);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const parent_after_resume = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, a, .limited(16 * 1024));
    defer a.free(parent_after_resume);
    try std.testing.expectEqualStrings(parent_before, parent_after_resume);

    const compact_event = try events.droidSession(a, "session-parent", project, "compact", null, null);
    defer a.free(compact_event);
    var compacted = try runDroidHook(io, &env, state_root, config_path, compact_event);
    defer compacted.deinit();
    try std.testing.expect(compacted.stdout.written().len > 0);
    const parent_after_compact = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, a, .limited(16 * 1024));
    defer a.free(parent_after_compact);
    try std.testing.expectEqualStrings(parent_before, parent_after_compact);

    const clear_event = try events.droidSession(a, "session-next", project, "clear", "session-parent", null);
    defer a.free(clear_event);
    var cleared = try runDroidHook(io, &env, state_root, config_path, clear_event);
    defer cleared.deinit();
    try std.testing.expect(cleared.stdout.written().len > 0);
    const next_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-next");
    defer a.free(next_path);
    const next_bytes = try std.Io.Dir.cwd().readFileAlloc(io, next_path, a, .limited(16 * 1024));
    defer a.free(next_bytes);
    var next_state = try std.json.parseFromSlice(hooks.SessionState, a, next_bytes, .{ .allocate = .alloc_always });
    defer next_state.deinit();
    try std.testing.expectEqual(@as(u32, 3), next_state.value.submissions);
    try std.testing.expectEqualStrings("turn-3", next_state.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 5), next_state.value.interval);

    const parent_after_clear = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, a, .limited(16 * 1024));
    defer a.free(parent_after_clear);
    try std.testing.expectEqualStrings(parent_before, parent_after_clear);

    const codex_same_id = try events.codexStart(a, "session-parent", project);
    defer a.free(codex_same_id);
    var codex = try runCodexHook(io, &env, state_root, config_path, codex_same_id);
    defer codex.deinit();
    try std.testing.expect(codex.stdout.written().len > 0);
    const codex_path = try hooks.statePathAlloc(a, state_root, hooks.harness_codex, "session-parent");
    defer a.free(codex_path);
    _ = try std.Io.Dir.cwd().statFile(io, codex_path, .{});

    const child_event = try events.droidSession(a, "session-child", project, "startup", null, "session-parent");
    defer a.free(child_event);
    var child = try runDroidHook(io, &env, state_root, config_path, child_event);
    defer child.deinit();
    try std.testing.expect(child.stdout.written().len > 0);
    const child_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-child");
    defer a.free(child_path);
    const child_bytes = try std.Io.Dir.cwd().readFileAlloc(io, child_path, a, .limited(16 * 1024));
    defer a.free(child_bytes);
    var child_state = try std.json.parseFromSlice(hooks.SessionState, a, child_bytes, .{ .allocate = .alloc_always });
    defer child_state.deinit();
    try std.testing.expectEqual(@as(u32, 0), child_state.value.submissions);
    const parent_after_child = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, a, .limited(16 * 1024));
    defer a.free(parent_after_child);
    try std.testing.expectEqualStrings(parent_before, parent_after_child);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_event = try events.droidSession(a, "session-managed", project, "startup", null, null);
    defer a.free(managed_event);
    var managed = try runDroidHook(io, &managed_env, state_root, config_path, managed_event);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-managed");
    defer a.free(managed_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, managed_path, .{}));

    const unrelated = try events.droidSession(a, "session-empty", empty_project, "startup", null, null);
    defer a.free(unrelated);
    var empty = try runDroidHook(io, &env, state_root, config_path, unrelated);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.stdout.written().len);
    const empty_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-empty");
    defer a.free(empty_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, empty_path, .{}));

    const stop_event = try events.droidStop(a, "session-parent", project);
    defer a.free(stop_event);
    var stopped = try runDroidHook(io, &env, state_root, config_path, stop_event);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);
    try std.testing.expectEqual(@as(usize, 0), stopped.stderr.written().len);

    var malformed = try runDroidHook(io, &env, state_root, config_path, "{");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.ok, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event") != null);
}

test "etiquette droid hook reminds on direct submits and preserves resume" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project with spaces/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project with spaces/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project with spaces" });
    defer a.free(project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const events = struct {
        const Start = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "SessionStart",
            source: []const u8,
            previous_session_id: ?[]const u8 = null,
        };
        const Prompt = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "UserPromptSubmit",
            message_id: ?[]const u8 = null,
            prompt: []const u8 = "same text every time",
        };
        const Tool = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8,
            tool_execution_count: u32 = 2,
            stop_hook_active: bool = false,
            task_name: []const u8 = "task",
        };

        fn start(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8, source: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
                .source = source,
            }, .{});
        }

        fn prompt(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8, message_id: ?[]const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Prompt{
                .session_id = session_id,
                .cwd = cwd,
                .message_id = message_id,
            }, .{});
        }

        fn tool(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8, name: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Tool{
                .session_id = session_id,
                .cwd = cwd,
                .hook_event_name = name,
            }, .{});
        }
    };

    const hooks = @import("etiquette/etiquette_hooks.zig");
    const startup = try events.start(a, "session-droid", project, "startup");
    defer a.free(startup);
    var first = try runDroidHook(io, &env, state_root, config_path, startup);
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    var first_json = try std.json.parseFromSlice(std.json.Value, a, first.stdout.written(), .{});
    defer first_json.deinit();
    const first_output = first_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", first_output.get("hookEventName").?.string);
    try std.testing.expect(std.mem.indexOf(u8, first_output.get("additionalContext").?.string, "Follow project rules.") != null);

    const first_prompt = try events.prompt(a, "session-droid", project, "message-1");
    defer a.free(first_prompt);
    var first_prompt_run = try runDroidHook(io, &env, state_root, config_path, first_prompt);
    defer first_prompt_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), first_prompt_run.stdout.written().len);

    const second_prompt = try events.prompt(a, "session-droid", project, "message-2");
    defer a.free(second_prompt);
    var second_prompt_run = try runDroidHook(io, &env, state_root, config_path, second_prompt);
    defer second_prompt_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), second_prompt_run.stdout.written().len);

    const state_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-droid");
    defer a.free(state_path);
    const before_tool = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(before_tool);
    for ([_][]const u8{ "Stop", "PreToolUse", "SubagentStop" }) |name| {
        const tool_event = try events.tool(a, "session-droid", project, name);
        defer a.free(tool_event);
        var tool_run = try runDroidHook(io, &env, state_root, config_path, tool_event);
        defer tool_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), tool_run.stdout.written().len);
        try std.testing.expectEqual(@as(usize, 0), tool_run.stderr.written().len);
    }
    const after_tool = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_tool);
    try std.testing.expectEqualStrings(before_tool, after_tool);

    const third_prompt = try events.prompt(a, "session-droid", project, "message-3");
    defer a.free(third_prompt);
    var third_prompt_run = try runDroidHook(io, &env, state_root, config_path, third_prompt);
    defer third_prompt_run.deinit();
    try expectHookContext(a, third_prompt_run.stdout.written(), "UserPromptSubmit", etiquette.reminder_sentence);

    const replay = try events.prompt(a, "session-droid", project, "message-3");
    defer a.free(replay);
    var replay_run = try runDroidHook(io, &env, state_root, config_path, replay);
    defer replay_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), replay_run.stdout.written().len);

    const compact_event = try events.start(a, "session-droid", project, "compact");
    defer a.free(compact_event);
    var compacted = try runDroidHook(io, &env, state_root, config_path, compact_event);
    defer compacted.deinit();
    try std.testing.expect(compacted.stdout.written().len > 0);
    const before_resume = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(before_resume);
    const resume_event = try events.start(a, "session-droid", project, "resume");
    defer a.free(resume_event);
    var resumed = try runDroidHook(io, &env, state_root, config_path, resume_event);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const after_resume = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_resume);
    try std.testing.expectEqualStrings(before_resume, after_resume);

    const fourth_prompt = try events.prompt(a, "session-droid", project, null);
    defer a.free(fourth_prompt);
    var fourth_prompt_run = try runDroidHook(io, &env, state_root, config_path, fourth_prompt);
    defer fourth_prompt_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), fourth_prompt_run.stdout.written().len);

    const fifth_prompt = try events.prompt(a, "session-droid", project, null);
    defer a.free(fifth_prompt);
    var fifth_prompt_run = try runDroidHook(io, &env, state_root, config_path, fifth_prompt);
    defer fifth_prompt_run.deinit();
    try expectHookContext(a, fifth_prompt_run.stdout.written(), "UserPromptSubmit", etiquette.reminder_sentence);

    const after_fifth = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_fifth);
    const stop_after_fifth = try events.tool(a, "session-droid", project, "Stop");
    defer a.free(stop_after_fifth);
    var stopped = try runDroidHook(io, &env, state_root, config_path, stop_after_fifth);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);
    const after_stop = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_stop);
    try std.testing.expectEqualStrings(after_fifth, after_stop);

    var state = try std.json.parseFromSlice(hooks.SessionState, a, after_stop, .{ .allocate = .alloc_always });
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 5), state.value.submissions);
    try std.testing.expectEqual(@as(u32, 2), state.value.interval);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_prompt = try events.prompt(a, "session-droid", project, null);
    defer a.free(managed_prompt);
    var managed = try runDroidHook(io, &managed_env, state_root, config_path, managed_prompt);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);

    const unknown_prompt = try events.prompt(a, "session-unknown", project, null);
    defer a.free(unknown_prompt);
    var unknown = try runDroidHook(io, &env, state_root, config_path, unknown_prompt);
    defer unknown.deinit();
    try std.testing.expectEqual(@as(usize, 0), unknown.stdout.written().len);
    const unknown_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-unknown");
    defer a.free(unknown_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, unknown_path, .{}));
}

test "etiquette agy hook delivers startup and user-turn reminders" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });
    try tmp.dir.createDirPath(io, "empty project");
    try tmp.dir.createDirPath(io, "transcripts");
    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const empty_project = try std.fs.path.join(a, &.{ repo, relative_root, "empty project" });
    defer a.free(empty_project);
    const transcripts = try std.fs.path.join(a, &.{ repo, relative_root, "transcripts" });
    defer a.free(transcripts);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "test/etiquette/agy_delivery.jsonl",
        a,
        .limited(2 * 1024 * 1024),
    );
    defer a.free(fixture);

    const Expect = struct {
        injectSteps: u32,
        contains: ?[]const u8 = null,
        stateSubmissions: ?u32 = null,
        lastTurnId: ?[]const u8 = null,
    };
    const Step = struct {
        type: []const u8,
        case: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        append: ?[]const u8 = null,
        hook: ?[]const u8 = null,
        expect: ?Expect = null,
    };
    const Case = struct {
        name: []u8,
        transcript: []u8,
        content: std.ArrayList(u8) = .empty,
    };

    var cases = std.StringHashMap(Case).init(a);
    defer {
        var key_iterator = cases.keyIterator();
        while (key_iterator.next()) |key| a.free(key.*);
        var iterator = cases.valueIterator();
        while (iterator.next()) |case| {
            a.free(case.name);
            a.free(case.transcript);
            case.content.deinit(a);
        }
        cases.deinit();
    }

    const hooks = @import("etiquette/etiquette_hooks.zig");
    var saw_meta = false;
    var steps_seen: usize = 0;

    var line_iterator = std.mem.splitScalar(u8, fixture, '\n');
    while (line_iterator.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var step_arena = std.heap.ArenaAllocator.init(a);
        defer step_arena.deinit();
        const step_allocator = step_arena.allocator();
        var parsed = std.json.parseFromSlice(Step, step_allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.panic("invalid agy delivery fixture line ({s}): {s}", .{ @errorName(err), line });
        };
        defer parsed.deinit();
        const step = parsed.value;
        if (std.mem.eql(u8, step.type, "meta")) {
            var meta = try std.json.parseFromSlice(std.json.Value, step_allocator, line, .{});
            defer meta.deinit();
            const object = meta.value.object;
            try std.testing.expectEqualStrings("agy-hook-delivery", object.get("fixture").?.string);
            try std.testing.expectEqualStrings("1.5.17", object.get("cliVersion").?.string);
            try std.testing.expectEqual(@as(i64, 2), object.get("config").?.object.get("reminderEvery").?.integer);
            const envelope = object.get("envelope").?.object;
            try std.testing.expectEqualStrings("injectSteps", envelope.get("top").?.string);
            try std.testing.expectEqualStrings("systemMessage.systemMessage", envelope.get("step").?.string);
            try std.testing.expectEqualStrings("{}", envelope.get("neutral").?.string);
            saw_meta = true;
            continue;
        }
        try std.testing.expectEqualStrings("step", step.type);
        steps_seen += 1;
        const case_name = step.case.?;
        const expected = step.expect.?;

        if (!cases.contains(case_name)) {
            const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{case_name});
            errdefer a.free(name);
            const transcript = try std.fs.path.join(a, &.{ transcripts, name });
            errdefer a.free(transcript);
            try cases.put(try a.dupe(u8, case_name), .{ .name = name, .transcript = transcript });
        }
        const case = cases.getPtr(case_name).?;
        if (step.append) |append| {
            try case.content.appendSlice(a, append);
            const relative_transcript = try std.fmt.allocPrint(a, "transcripts/{s}", .{case.name});
            defer a.free(relative_transcript);
            try tmp.dir.writeFile(io, .{ .sub_path = relative_transcript, .data = case.content.items });
        }

        const project_value: []const u8 = if (std.mem.indexOf(u8, step.hook.?, "{{EMPTY}}") != null) empty_project else project;
        const substituted = try std.mem.replaceOwned(u8, step_allocator, step.hook.?, "{{PROJECT}}", project_value);
        const hook_bytes = try std.mem.replaceOwned(u8, step_allocator, substituted, "{{EMPTY}}", empty_project);
        const with_transcript = try std.mem.replaceOwned(u8, step_allocator, hook_bytes, "{{TRANSCRIPT}}", case.transcript);

        var hook_run = try runAgyHook(io, &env, state_root, config_path, step.kind.?, with_transcript);
        defer hook_run.deinit();
        try std.testing.expectEqual(ExitCode.ok, hook_run.code);
        try std.testing.expectEqual(@as(usize, 0), hook_run.stderr.written().len);

        var output = try std.json.parseFromSlice(std.json.Value, a, hook_run.stdout.written(), .{});
        defer output.deinit();
        try std.testing.expect(output.value == .object);
        if (expected.injectSteps == 0) {
            try std.testing.expectEqualStrings("{}\n", hook_run.stdout.written());
            try std.testing.expect(output.value.object.get("injectSteps") == null);
        } else {
            const steps_value = output.value.object.get("injectSteps") orelse {
                std.debug.panic("step {d} ({s}/{s}) expected {d} injectSteps, got {s}", .{
                    steps_seen,
                    case_name,
                    step.kind.?,
                    expected.injectSteps,
                    hook_run.stdout.written(),
                });
            };
            const steps = steps_value.array;
            try std.testing.expectEqual(@as(usize, expected.injectSteps), steps.items.len);
            var instructions: std.ArrayList(u8) = .empty;
            defer instructions.deinit(a);
            for (steps.items) |inject_step| {
                const message = inject_step.object.get("systemMessage").?.object.get("systemMessage").?.string;
                try instructions.appendSlice(a, message);
            }
            if (expected.contains) |needle| {
                try std.testing.expect(std.mem.indexOf(u8, instructions.items, needle) != null);
            }
            if (std.mem.indexOf(u8, instructions.items, etiquette.reminder_sentence) != null) {
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, instructions.items, etiquette.reminder_sentence));
            }
        }

        if (expected.stateSubmissions) |submissions| {
            const conversation = try std.fmt.allocPrint(a, "conversation-{s}", .{case_name});
            defer a.free(conversation);
            const state_path = try hooks.statePathAlloc(a, state_root, hooks.harness_agy, conversation);
            defer a.free(state_path);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
            defer a.free(bytes);
            var state = try std.json.parseFromSlice(hooks.SessionState, a, bytes, .{ .allocate = .alloc_always });
            defer state.deinit();
            try std.testing.expectEqual(submissions, state.value.submissions);
            if (expected.lastTurnId) |turn_id| {
                try std.testing.expectEqualStrings(turn_id, state.value.last_turn_id.?);
            }
        }
    }

    try std.testing.expect(saw_meta);
    try std.testing.expect(steps_seen > 0);

    const unrelated_path = try hooks.statePathAlloc(a, state_root, hooks.harness_agy, "conversation-unrelated");
    defer a.free(unrelated_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, unrelated_path, .{}));
}

test "etiquette agy hook stays neutral for a managed child" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);

    const startup = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-managed","hookEventName":"SessionStart","cwd":"{s}","workspacePaths":["{s}"]}}
    , .{ project, project });
    defer a.free(startup);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");

    var managed = try runAgyHook(io, &managed_env, state_root, null, "session-start", startup);
    defer managed.deinit();
    try std.testing.expectEqual(ExitCode.ok, managed.code);
    try std.testing.expectEqualStrings("{}\n", managed.stdout.written());
    try std.testing.expectEqual(@as(usize, 0), managed.stderr.written().len);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");
    var direct = try runAgyHook(io, &env, state_root, null, "session-start", startup);
    defer direct.deinit();
    try std.testing.expectEqual(ExitCode.ok, direct.code);
    try std.testing.expect(std.mem.indexOf(u8, direct.stdout.written(), "Follow project rules.") != null);

    const hooks = @import("etiquette/etiquette_hooks.zig");
    const managed_path = try hooks.statePathAlloc(a, state_root, hooks.harness_agy, "conversation-managed");
    defer a.free(managed_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, managed_path, a, .limited(16 * 1024));
    defer a.free(bytes);
    var state = try std.json.parseFromSlice(hooks.SessionState, a, bytes, .{ .allocate = .alloc_always });
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 0), state.value.submissions);

    var unknown = try runAgyHook(io, &env, state_root, null, "stop", startup);
    defer unknown.deinit();
    try std.testing.expectEqual(ExitCode.usage, unknown.code);
    try std.testing.expect(std.mem.indexOf(u8, unknown.stderr.written(), "Unknown etiquette hook adapter.") != null);

    var malformed = try runAgyHook(io, &env, state_root, null, "pre-invocation", "{");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.ok, malformed.code);
    try std.testing.expectEqualStrings("{}\n", malformed.stdout.written());
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event JSON") != null);
}

test "etiquette enable writes codex droid and agy hooks once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const gemini = try std.fs.path.join(a, &.{ home, ".gemini", "config" });
    defer a.free(gemini);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const codex_hooks = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(codex_hooks);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const agy_hooks = try std.fs.path.join(a, &.{ gemini, "hooks.json" });
    defer a.free(agy_hooks);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "Matcha Tools", "matcha" });
    defer a.free(matcha_exe);
    const expected_codex_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .codex);
    defer a.free(expected_codex_command);
    const expected_droid_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .droid);
    defer a.free(expected_droid_command);
    const expected_session_start = try etiquette_install.agyHookCommandAlloc(
        a,
        matcha_exe,
        etiquette_install.agy_session_start_command,
    );
    defer a.free(expected_session_start);
    const expected_pre_invocation = try etiquette_install.agyHookCommandAlloc(
        a,
        matcha_exe,
        etiquette_install.agy_pre_invocation_command,
    );
    defer a.free(expected_pre_invocation);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, gemini);
    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = codex_hooks,
        .data =
        \\{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo codex-user"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_hooks,
        .data =
        \\{"Stop":[{"hooks":[{"type":"command","command":"echo droid-user"}]}]}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = agy_hooks,
        .data =
        \\{"my-linter":{"PostToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"./scripts/lint.sh","timeout":10}]}]},"safety-gate":{"enabled":false,"PreToolUse":[{"hooks":[{"type":"command","command":"./scripts/gate.sh"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var first = try runEnableArgs(io, &env, root, matcha_exe, &.{ "codex", "droid", "agy" });
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    try std.testing.expectEqual(@as(usize, 0), first.stderr.written().len);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), agy_hooks) != null);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Review the active hooks with /hooks in agy.") != null);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), droid_hooks) != null);

    const ignore_bytes = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_bytes);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_bytes);

    const codex_bytes = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_bytes);
    var codex_document = try std.json.parseFromSlice(std.json.Value, a, codex_bytes, .{});
    defer codex_document.deinit();
    const codex_hook_object = codex_document.value.object.get("hooks").?.object;
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(codex_hook_object.get("SessionStart").?, expected_codex_command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(codex_hook_object.get("UserPromptSubmit").?, expected_codex_command));
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "echo codex-user") != null);

    const droid_bytes = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(droid_bytes);
    var droid_document = try std.json.parseFromSlice(std.json.Value, a, droid_bytes, .{});
    defer droid_document.deinit();
    const droid_hook_object = droid_document.value.object;
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(droid_hook_object.get("SessionStart").?, expected_droid_command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(droid_hook_object.get("UserPromptSubmit").?, expected_droid_command));
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "echo droid-user") != null);

    const agy_bytes = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(agy_bytes);
    var agy_document = try std.json.parseFromSlice(std.json.Value, a, agy_bytes, .{});
    defer agy_document.deinit();
    const groups = agy_document.value.object;
    try std.testing.expect(groups.get("my-linter") != null);
    try std.testing.expect(groups.get("safety-gate") != null);
    try std.testing.expectEqual(false, groups.get("safety-gate").?.object.get("enabled").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "./scripts/lint.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "\"timeout\":10") != null);
    const matcha_group = groups.get(etiquette_install.agy_group_name).?.object;
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(matcha_group.get("SessionStart").?, expected_session_start));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(matcha_group.get("PreInvocation").?, expected_pre_invocation));
    for ([_][]const u8{ "SessionStart", "PreInvocation" }) |event_name| {
        const handlers = matcha_group.get(event_name).?.array.items;
        try std.testing.expectEqual(@as(usize, 1), handlers.len);
        try std.testing.expect(handlers[0].object.get("command") != null);
        try std.testing.expect(handlers[0].object.get("hooks") == null);
        try std.testing.expect(handlers[0].object.get("matcher") == null);
    }

    var second = try runEnableArgs(io, &env, root, matcha_exe, &.{ "codex", "droid", "agy" });
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, second.stdout.written(), "Unchanged "));
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
    const droid_second = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(droid_second);
    try std.testing.expectEqualStrings(droid_bytes, droid_second);
    const agy_second = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(agy_second);
    try std.testing.expectEqualStrings(agy_bytes, agy_second);
    const ignore_second = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_second);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_second);

    var detected = try runEnableCommand(io, &env, root, matcha_exe, "");
    defer detected.deinit();
    try std.testing.expectEqual(ExitCode.ok, detected.code);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, detected.stdout.written(), "Unchanged "));
    try std.testing.expectEqual(@as(usize, 0), detected.stderr.written().len);
    const detected_agy = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(detected_agy);
    try std.testing.expectEqualStrings(agy_bytes, detected_agy);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agy_hooks, .data = "{broken" });
    var malformed = try runEnableArgs(io, &env, root, matcha_exe, &.{"agy"});
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.failure, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), agy_hooks) != null);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "Invalid agy hooks file") != null);
    const after_malformed = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(after_malformed);
    try std.testing.expectEqualStrings("{broken", after_malformed);
    const ignore_after = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_after);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_after);
}

test "etiquette disable removes hooks and git exclusion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const gemini = try std.fs.path.join(a, &.{ home, ".gemini", "config" });
    defer a.free(gemini);
    const codex_hooks = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(codex_hooks);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const agy_hooks = try std.fs.path.join(a, &.{ gemini, "hooks.json" });
    defer a.free(agy_hooks);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "matcha" });
    defer a.free(matcha_exe);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, gemini);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = codex_hooks,
        .data =
        \\{"description":"keep","hooks":{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo codex-user"}]}],"Stop":[{"hooks":[{"type":"command","command":"echo stop"}]}]},"other":{"keep":true}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_hooks,
        .data =
        \\{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo hooks-session"}]}],"Stop":[{"hooks":[{"type":"command","command":"echo stop"}]}]}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = agy_hooks,
        .data =
        \\{"my-linter":{"PostToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"./scripts/lint.sh","timeout":10}]}]},"safety-gate":{"enabled":false,"PreToolUse":[{"hooks":[{"type":"command","command":"./scripts/gate.sh"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var absent = try runDisableCommand(io, &env, root, "codex");
    defer absent.deinit();
    try std.testing.expectEqual(ExitCode.ok, absent.code);
    try std.testing.expectEqual(@as(usize, 0), absent.stderr.written().len);
    try std.testing.expect(std.mem.indexOf(u8, absent.stdout.written(), "Codex hook registration was not present.") != null);
    const ignore_absent = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_absent);
    try std.testing.expectEqualStrings("# keep\n", ignore_absent);

    var enabled = try runEnableArgs(io, &env, root, matcha_exe, &.{ "codex", "droid", "agy" });
    defer enabled.deinit();
    try std.testing.expectEqual(ExitCode.ok, enabled.code);
    const ignore_enabled = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_enabled);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_enabled);

    var disabled = try runDisableArgs(io, &env, root, &.{ "codex", "droid", "agy" });
    defer disabled.deinit();
    try std.testing.expectEqual(ExitCode.ok, disabled.code);
    try std.testing.expectEqual(@as(usize, 0), disabled.stderr.written().len);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, disabled.stdout.written(), "Wrote "));

    const ignore_disabled = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_disabled);
    try std.testing.expectEqualStrings("# keep\n", ignore_disabled);

    const codex_bytes = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_bytes);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "etiquette hook codex") == null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "echo codex-user") != null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "echo stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "\"description\":\"keep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "\"other\":{\"keep\":true}") != null);

    const droid_bytes = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(droid_bytes);
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "etiquette hook droid") == null);
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "echo hooks-session") != null);
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "echo stop") != null);

    const agy_bytes = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(agy_bytes);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "etiquette hook agy") == null);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "./scripts/lint.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "./scripts/gate.sh") != null);
    var agy_document = try std.json.parseFromSlice(std.json.Value, a, agy_bytes, .{});
    defer agy_document.deinit();
    try std.testing.expect(agy_document.value.object.get(etiquette_install.agy_group_name) == null);
    try std.testing.expect(agy_document.value.object.get("my-linter") != null);
    try std.testing.expect(agy_document.value.object.get("safety-gate") != null);

    var second = try runDisableArgs(io, &env, root, &.{ "codex", "droid", "agy" });
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, second.stdout.written(), "Unchanged "));
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
}

const HookRun = struct {
    code: ExitCode,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn deinit(self: *HookRun) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }
};

fn expectHookContext(
    allocator: std.mem.Allocator,
    stdout: []const u8,
    event_name: []const u8,
    expected_context: []const u8,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, stdout, .{});
    defer parsed.deinit();
    const output = parsed.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings(event_name, output.get("hookEventName").?.string);
    try std.testing.expectEqualStrings(expected_context, output.get("additionalContext").?.string);
}

fn runCodexHook(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    input: []const u8,
) !HookRun {
    const argv = [_][]const u8{ "etiquette", "hook", "codex" };
    return runHookArgs(&argv, io, environment, state_root, config_path, input);
}

fn runDroidHook(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    input: []const u8,
) !HookRun {
    const argv = [_][]const u8{ "etiquette", "hook", "droid" };
    return runHookArgs(&argv, io, environment, state_root, config_path, input);
}

fn runAgyHook(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    kind: []const u8,
    input: []const u8,
) !HookRun {
    const argv = [_][]const u8{ "etiquette", "hook", "agy", kind };
    return runHookArgs(&argv, io, environment, state_root, config_path, input);
}

fn runHookArgs(
    argv: []const []const u8,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    input: []const u8,
) !HookRun {
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stderr.deinit();
    const code = try runArgsRuntimeWithInputs(
        std.testing.allocator,
        argv,
        io,
        &stdout.writer,
        &stderr.writer,
        null,
        environment,
        null,
        .{
            .stdin_bytes = input,
            .etiquette_state_root = state_root,
            .etiquette_config_path = config_path,
        },
    );
    return .{ .code = code, .stdout = stdout, .stderr = stderr };
}

fn runEnableCommand(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    matcha_exe: []const u8,
    args: []const u8,
) !HookRun {
    const names: []const []const u8 = if (args.len == 0) &.{} else &.{args};
    return runEnableArgs(io, environment, root, matcha_exe, names);
}

fn runDisableCommand(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    args: []const u8,
) !HookRun {
    const names: []const []const u8 = if (args.len == 0) &.{} else &.{args};
    return runDisableArgs(io, environment, root, names);
}

fn runDisableArgs(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    names: []const []const u8,
) !HookRun {
    return runEtiquetteActionArgs(io, environment, root, "", "disable", names);
}

fn runEnableArgs(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    matcha_exe: []const u8,
    names: []const []const u8,
) !HookRun {
    return runEtiquetteActionArgs(io, environment, root, matcha_exe, "enable", names);
}

fn runEtiquetteActionArgs(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    matcha_exe: []const u8,
    action: []const u8,
    names: []const []const u8,
) !HookRun {
    var argv: [8][]const u8 = undefined;
    argv[0] = "etiquette";
    argv[1] = action;
    @memcpy(argv[2..][0..names.len], names);
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stderr.deinit();
    const code = try runArgsRuntimeWithInputs(
        std.testing.allocator,
        argv[0 .. 2 + names.len],
        io,
        &stdout.writer,
        &stderr.writer,
        null,
        environment,
        null,
        .{
            .install_matcha_exe = matcha_exe,
            .install_cwd = root,
        },
    );
    return .{ .code = code, .stdout = stdout, .stderr = stderr };
}

fn gitRun(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
    argv: []const []const u8,
) !std.process.RunResult {
    return std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environment,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
}

fn countCommandHandlers(event: std.json.Value, command: []const u8) usize {
    if (event != .array) return 0;
    var count: usize = 0;
    for (event.array.items) |entry| {
        if (entry != .object) continue;
        if (entry.object.get("command")) |value| {
            if (value == .string and std.mem.eql(u8, value.string, command)) count += 1;
        }
        const handlers = entry.object.get("hooks") orelse continue;
        if (handlers != .array) continue;
        for (handlers.array.items) |handler| {
            if (handler != .object) continue;
            const handler_command = handler.object.get("command") orelse continue;
            if (handler_command == .string and std.mem.eql(u8, handler_command.string, command)) {
                count += 1;
            }
        }
    }
    return count;
}

test "etiquette enable writes codex hooks and git exclusion once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const hooks_path = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(hooks_path);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "Matcha Tools", "it's", "matcha" });
    defer a.free(matcha_exe);
    const custom_ignore = try std.fs.path.join(a, &.{ root, "custom ignore file" });
    defer a.free(custom_ignore);
    const expected_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .codex);
    defer a.free(expected_command);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = hooks_path,
        .data =
        \\{"description":"keep","hooks":{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo user"}]}],"Stop":[{"hooks":[{"type":"command","command":"echo stop"}]}]},"other":{"keep":true}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = ignore_path,
        .data = "# keep\n*.tmp",
    });
    try std.Io.Dir.cwd().setFilePermissions(io, ignore_path, @fromBackingInt(0o600), .{});

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var first = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Wrote ") != null);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "native trust activation") != null);
    try std.testing.expectEqual(@as(usize, 0), first.stderr.written().len);

    const ignore_bytes = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_bytes);
    try std.testing.expectEqualStrings("# keep\n*.tmp\netiquette/\n", ignore_bytes);
    const ignore_stat = try std.Io.Dir.cwd().statFile(io, ignore_path, .{});
    try std.testing.expect((@backingInt(ignore_stat.permissions) & 0o777) == 0o600);

    const hooks_bytes = try std.Io.Dir.cwd().readFileAlloc(io, hooks_path, a, .limited(64 * 1024));
    defer a.free(hooks_bytes);
    var document = try std.json.parseFromSlice(std.json.Value, a, hooks_bytes, .{});
    defer document.deinit();
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "\"description\":\"keep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo user") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "\"other\":{\"keep\":true}") != null);
    const hooks = document.value.object.get("hooks").?.object;
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(hooks.get("SessionStart").?, expected_command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(hooks.get("UserPromptSubmit").?, expected_command));

    var second = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, second.stdout.written(), "Unchanged "));
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
    const second_hooks = try std.Io.Dir.cwd().readFileAlloc(io, hooks_path, a, .limited(64 * 1024));
    defer a.free(second_hooks);
    var second_document = try std.json.parseFromSlice(std.json.Value, a, second_hooks, .{});
    defer second_document.deinit();
    const second_hooks_object = second_document.value.object.get("hooks").?.object;
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(second_hooks_object.get("SessionStart").?, expected_command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(second_hooks_object.get("UserPromptSubmit").?, expected_command));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = custom_ignore, .data = "# custom" });
    var config_result = try gitRun(a, io, &env, root, &.{ "git", "config", "--global", "core.excludesFile", custom_ignore });
    defer a.free(config_result.stdout);
    defer a.free(config_result.stderr);
    try std.testing.expect(config_result.term.success());

    var custom = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer custom.deinit();
    try std.testing.expectEqual(ExitCode.ok, custom.code);
    const custom_bytes = try std.Io.Dir.cwd().readFileAlloc(io, custom_ignore, a, .limited(64 * 1024));
    defer a.free(custom_bytes);
    try std.testing.expectEqualStrings("# custom\netiquette/\n", custom_bytes);
    const xdg_after_custom = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(xdg_after_custom);
    try std.testing.expectEqualStrings("# keep\n*.tmp\netiquette/\n", xdg_after_custom);

    const git_repo = try std.fs.path.join(a, &.{ root, "repo" });
    defer a.free(git_repo);
    const git_etiquette = try std.fs.path.join(a, &.{ git_repo, "etiquette" });
    defer a.free(git_etiquette);
    try std.Io.Dir.cwd().createDirPath(io, git_etiquette);
    const tracked_path = try std.fs.path.join(a, &.{ git_repo, "etiquette", "style.md" });
    defer a.free(tracked_path);
    const project_ignore = try std.fs.path.join(a, &.{ git_repo, ".gitignore" });
    defer a.free(project_ignore);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tracked_path, .data = "rules\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = project_ignore, .data = "project-only\n" });

    var init_result = try gitRun(a, io, &env, git_repo, &.{ "git", "init", "-q" });
    defer a.free(init_result.stdout);
    defer a.free(init_result.stderr);
    try std.testing.expect(init_result.term.success());

    var ignored = try gitRun(a, io, &env, git_repo, &.{ "git", "check-ignore", "-v", "etiquette/style.md" });
    defer a.free(ignored.stdout);
    defer a.free(ignored.stderr);
    try std.testing.expect(ignored.term.success());
    try std.testing.expect(std.mem.indexOf(u8, ignored.stdout, custom_ignore) != null);

    var add_result = try gitRun(a, io, &env, git_repo, &.{ "git", "add", "-f", "etiquette/style.md" });
    defer a.free(add_result.stdout);
    defer a.free(add_result.stderr);
    try std.testing.expect(add_result.term.success());
    var tracked_before = try gitRun(a, io, &env, git_repo, &.{ "git", "ls-files", "--stage", "etiquette/style.md" });
    defer a.free(tracked_before.stdout);
    defer a.free(tracked_before.stderr);
    try std.testing.expect(tracked_before.term.success());
    try std.testing.expect(tracked_before.stdout.len > 0);

    var after_tracked = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer after_tracked.deinit();
    try std.testing.expectEqual(ExitCode.ok, after_tracked.code);
    var tracked_after = try gitRun(a, io, &env, git_repo, &.{ "git", "ls-files", "--stage", "etiquette/style.md" });
    defer a.free(tracked_after.stdout);
    defer a.free(tracked_after.stderr);
    try std.testing.expect(tracked_after.term.success());
    try std.testing.expectEqualStrings(tracked_before.stdout, tracked_after.stdout);

    var tracked_ignored = try gitRun(a, io, &env, git_repo, &.{ "git", "check-ignore", "-v", "etiquette/style.md" });
    defer a.free(tracked_ignored.stdout);
    defer a.free(tracked_ignored.stderr);
    try std.testing.expect(!tracked_ignored.term.success());
    const project_ignore_after = try std.Io.Dir.cwd().readFileAlloc(io, project_ignore, a, .limited(64 * 1024));
    defer a.free(project_ignore_after);
    try std.testing.expectEqualStrings("project-only\n", project_ignore_after);
}

test "etiquette enable writes droid hooks and preserves effective handlers" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const codex_hooks = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(codex_hooks);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const droid_settings = try std.fs.path.join(a, &.{ factory, "settings.json" });
    defer a.free(droid_settings);
    const droid_legacy = try std.fs.path.join(a, &.{ factory, "hooks", "hooks.json" });
    defer a.free(droid_legacy);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "Matcha Tools", "matcha" });
    defer a.free(matcha_exe);
    const expected_codex_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .codex);
    defer a.free(expected_codex_command);
    const expected_droid_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .droid);
    defer a.free(expected_droid_command);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = codex_hooks,
        .data =
        \\{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo codex-user"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_hooks,
        .data =
        \\{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo hooks-session"}]}],"Stop":[{"hooks":[{"type":"command","command":"echo stop"}]}]}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_settings,
        .data =
        \\{"theme":"keep","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo shadowed-session"}]}],"UserPromptSubmit":[{"matcher":"ignored","hooks":[{"type":"command","command":"echo settings-prompt","timeout":30}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var codex_install = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer codex_install.deinit();
    try std.testing.expectEqual(ExitCode.ok, codex_install.code);
    const codex_before = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_before);

    var first = try runEnableCommand(io, &env, root, matcha_exe, "droid");
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Wrote ") != null);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Droid reloads user hooks") != null);
    try std.testing.expectEqual(@as(usize, 0), first.stderr.written().len);

    const codex_after = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_after);
    try std.testing.expectEqualStrings(codex_before, codex_after);

    const ignore_before = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_before);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_before);

    const settings_before = try std.Io.Dir.cwd().readFileAlloc(io, droid_settings, a, .limited(64 * 1024));
    defer a.free(settings_before);
    const hooks_bytes = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(hooks_bytes);
    var document = try std.json.parseFromSlice(std.json.Value, a, hooks_bytes, .{});
    defer document.deinit();
    try std.testing.expect(document.value.object.get("SessionStart") != null);
    try std.testing.expect(document.value.object.get("UserPromptSubmit") != null);
    try std.testing.expect(document.value.object.get("Stop") != null);
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(document.value.object.get("SessionStart").?, expected_droid_command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(document.value.object.get("UserPromptSubmit").?, expected_droid_command));
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo hooks-session") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo settings-prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "\"timeout\":30") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo shadowed-session") == null);
    const settings_after = try std.Io.Dir.cwd().readFileAlloc(io, droid_settings, a, .limited(64 * 1024));
    defer a.free(settings_after);
    try std.testing.expectEqualStrings(settings_before, settings_after);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, droid_legacy, .{}));

    var second = try runEnableCommand(io, &env, root, matcha_exe, "droid");
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, second.stdout.written(), "Unchanged "));
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
    const hooks_second = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(hooks_second);
    try std.testing.expectEqualStrings(hooks_bytes, hooks_second);
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(document.value.object.get("SessionStart").?, expected_droid_command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(document.value.object.get("UserPromptSubmit").?, expected_droid_command));

    var no_name = try runEnableCommand(io, &env, root, matcha_exe, "");
    defer no_name.deinit();
    try std.testing.expectEqual(ExitCode.ok, no_name.code);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, no_name.stdout.written(), "Unchanged "));
    try std.testing.expectEqual(@as(usize, 0), no_name.stderr.written().len);
}

test "etiquette enable rejects malformed droid hooks before writes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);

    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = droid_hooks, .data = "{broken" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("PATH", "/usr/bin:/bin");

    var malformed = try runEnableCommand(io, &env, root, "/tmp/matcha", "droid");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.failure, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), droid_hooks) != null);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "Invalid Droid hooks file") != null);
    const after_malformed = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(after_malformed);
    try std.testing.expectEqualStrings("{broken", after_malformed);
    const ignore_after = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(ignore_after);
    try std.testing.expectEqualStrings("# keep\n", ignore_after);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = droid_hooks, .data = "{}" });
    var repaired = try runEnableCommand(io, &env, root, "/tmp/matcha", "droid");
    defer repaired.deinit();
    try std.testing.expectEqual(ExitCode.ok, repaired.code);
    const repaired_ignore = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(repaired_ignore);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", repaired_ignore);
    const repaired_hooks = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(repaired_hooks);
    var document = try std.json.parseFromSlice(std.json.Value, a, repaired_hooks, .{});
    defer document.deinit();
    const command = try etiquette_install.hookCommandAlloc(a, "/tmp/matcha", .droid);
    defer a.free(command);
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(document.value.object.get("SessionStart").?, command));
    try std.testing.expectEqual(@as(usize, 1), countCommandHandlers(document.value.object.get("UserPromptSubmit").?, command));
}

test "etiquette enable rejects malformed hooks and unknown harness before writes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const hooks_path = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(hooks_path);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hooks_path, .data = "{broken" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin");

    var help = try runEnableCommand(io, &env, root, "/tmp/matcha", "--help");
    defer help.deinit();
    try std.testing.expectEqual(ExitCode.ok, help.code);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout.written(), "enable [codex|droid|agy]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout.written(), "disable [codex|droid|agy]") != null);

    var malformed = try runEnableCommand(io, &env, root, "/tmp/matcha", "codex");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.failure, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), hooks_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "Invalid Codex hooks file") != null);
    const after_malformed_hooks = try std.Io.Dir.cwd().readFileAlloc(io, hooks_path, a, .limited(64 * 1024));
    defer a.free(after_malformed_hooks);
    try std.testing.expectEqualStrings("{broken", after_malformed_hooks);
    const after_malformed_ignore = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(after_malformed_ignore);
    try std.testing.expectEqualStrings("# keep\n", after_malformed_ignore);

    var unknown = try runEnableCommand(io, &env, root, "/tmp/matcha", "cursor");
    defer unknown.deinit();
    try std.testing.expectEqual(ExitCode.usage, unknown.code);
    try std.testing.expect(std.mem.indexOf(u8, unknown.stderr.written(), "Unknown etiquette enable harness: cursor") != null);
    const after_unknown_ignore = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(after_unknown_ignore);
    try std.testing.expectEqualStrings("# keep\n", after_unknown_ignore);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hooks_path, .data = "{}" });
    var repaired = try runEnableCommand(io, &env, root, "/tmp/matcha", "codex");
    defer repaired.deinit();
    try std.testing.expectEqual(ExitCode.ok, repaired.code);
    try std.testing.expect(std.mem.indexOf(u8, repaired.stdout.written(), "native trust activation") != null);
    const repaired_ignore = try std.Io.Dir.cwd().readFileAlloc(io, ignore_path, a, .limited(64 * 1024));
    defer a.free(repaired_ignore);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", repaired_ignore);

    var no_name = try runEnableCommand(io, &env, root, "/tmp/matcha", "");
    defer no_name.deinit();
    try std.testing.expectEqual(ExitCode.ok, no_name.code);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, no_name.stdout.written(), "Unchanged "));
}

test "loop resume CLI reports a missing ID without an internal error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(store_root);
    var stdout_buffer: [2048]u8 = undefined;
    var stderr_buffer: [2048]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgsWithLoopStoreRoot(std.testing.allocator, &.{ "loop", "resume", "6722c1a0-ffff" }, std.testing.io, &stdout, &stderr, store_root);
    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Loop not found:") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Internal error:") == null);
}

test "configured CLI captures winning prompt and saved settings" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const project = try std.fmt.allocPrint(a, "{s}/selected.json", .{root});
    defer a.free(project);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "selected.json", .data = "{\"schema_version\":1,\"loop\":{\"backend\":\"droid\",\"backend_bin\":\"./custom worker\",\"model\":\"captured-model\",\"max_turns\":7,\"prompt_file\":\"task.md\",\"verify_enabled\":false,\"yolo\":true,\"output_mode\":\"quiet\"}}" });
    const file_prompt = "  first page\n\nsecond page\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "task.md", .data = file_prompt });
    var store = try loop_store.Store.init(a, std.testing.io, root);
    defer store.deinit();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const cases = [_]struct { args: []const []const u8, stdin: []const u8, expected: []const u8 }{
        .{ .args = &.{}, .stdin = " \n", .expected = file_prompt },
        .{ .args = &.{ "explicit", "--max-turns", "5" }, .stdin = "ignored pipe", .expected = "explicit" },
        .{ .args = &.{}, .stdin = "  pipe\nmultiline\n", .expected = "  pipe\nmultiline\n" },
    };
    for (cases, 0..) |case, index| {
        if (index == 1) try tmp.dir.deleteFile(std.testing.io, "task.md");
        var fake = ResumeCliFake{ .allocator = a, .store = &store };
        defer fake.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(a);
        defer err.deinit();
        const code = try runLoopCommandWithInputs(std.testing.allocator, std.testing.io, case.args, &out.writer, &err.writer, root, &env, fake.runner(), .{ .project_path = project, .stdin_bytes = case.stdin });
        try std.testing.expectEqual(ExitCode.ok, code);
        const id = (try store.resolveLatestLoopId()).?;
        defer a.free(id);
        const ids = try store.listLoopIds();
        defer {
            for (ids) |v| a.free(v);
            a.free(ids);
        }
        var found = false;
        for (ids) |candidate| {
            var state = try store.loadState(candidate);
            defer state.deinit();
            if (!std.mem.eql(u8, state.value.objective, case.expected)) continue;
            found = true;
            try std.testing.expectEqualStrings(cwd, state.value.cwd);
            try std.testing.expectEqualStrings("captured-model", state.value.model.?);
            const expected_binary = try loop_config.resolveExecutablePath(a, std.testing.io, root, "./custom worker");
            defer a.free(expected_binary);
            try std.testing.expectEqualStrings(expected_binary, state.value.backend_bin.?);
            try std.testing.expectEqual(loop_options.BackendKind.droid, state.value.backend);
            try std.testing.expectEqual(@as(u32, if (index == 1) 5 else 7), state.value.max_turns.?);
            try std.testing.expectEqual(loop_store.LoopStatus.complete, state.value.status);
        }
        try std.testing.expect(found);
    }
}

const TwoRoleCliFake = struct {
    store: *loop_store.Store,
    calls: usize = 0,
    fn runner(self: *TwoRoleCliFake) loop_backend.BackendRunner {
        return .{ .context = self, .runTurnFn = runTurn };
    }
    fn runTurn(context: *anyopaque, request: loop_backend.TurnRequest) !loop_backend.TurnExecutionResult {
        const self: *TwoRoleCliFake = @ptrCast(@alignCast(context));
        var state = try self.store.loadState(request.loop_id);
        defer state.deinit();
        const verifying = self.calls == 1;
        try std.testing.expectEqualStrings(request.loop_id, request.environ_map.get("MATCHA_LOOP_ID").?);
        try std.testing.expectEqualStrings("shared", request.environ_map.get("FIXTURE_ENV").?);
        try std.testing.expectEqualStrings(if (verifying) "/verifier executable" else "/worker executable", request.argv[0]);
        var found_worker = false;
        var found_verifier = false;
        var found_model = false;
        for (request.argv) |arg| {
            if (std.mem.eql(u8, arg, "--worker-only")) found_worker = true;
            if (std.mem.eql(u8, arg, "--verifier-only")) found_verifier = true;
            if (std.mem.eql(u8, arg, if (verifying) "verifier-model" else "worker-model")) found_model = true;
        }
        try std.testing.expect(found_model);
        try std.testing.expectEqual(!verifying, found_worker);
        try std.testing.expectEqual(verifying, found_verifier);
        if (verifying) {
            try std.testing.expect(request.on_session_id == null);
            try std.testing.expectEqual(ExitCode.ok, try verifyLoop(self.store, request.loop_id, .{ .passed = true }, request.diagnostics.?, request.diagnostics.?));
        } else {
            try std.testing.expectEqual(ExitCode.ok, try updateLoop(self.store, request.loop_id, .{ .status = .complete, .summary = "ready" }, request.diagnostics.?, request.diagnostics.?));
        }
        self.calls += 1;
        return .{ .allocator = self.store.allocator, .exit_code = 0, .session_id = try self.store.allocator.dupe(u8, "worker-session"), .tokens_used = 1, .last_assistant_text = null, .stderr_tail = try self.store.allocator.dupe(u8, ""), .was_interrupted = false };
    }
};

test "CLI verifier overrides reach separate roles and survive callback writes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const project = try std.fs.path.join(a, &.{ root, "absent.json" });
    defer a.free(project);
    var store = try loop_store.Store.init(a, std.testing.io, root);
    defer store.deinit();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("FIXTURE_ENV", "shared");
    var fake = TwoRoleCliFake{ .store = &store };
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const result = try runLoopCommandWithInputs(std.testing.allocator, std.testing.io, &.{ "task", "--backend-bin=/worker executable", "--model=worker-model", "--verifier=agy", "--verifier-model=verifier-model", "--verifier-bin=/verifier executable", "--verifier-arg=--verifier-only", "--json", "--", "--worker-only" }, &output.writer, &diagnostic.writer, root, &env, fake.runner(), .{ .project_path = project });
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    const id = (try store.resolveLatestLoopId()).?;
    defer a.free(id);
    var state = try store.loadState(id);
    defer state.deinit();
    try std.testing.expectEqualStrings("verifier-model", state.value.verifier_options.model.?);
    try std.testing.expect(state.value.verifier_options.model_explicit);
    try std.testing.expectEqualStrings("/verifier executable", state.value.verifier_options.backend_bin.?);
    try std.testing.expectEqualStrings("--verifier-only", state.value.verifier_options.args[0]);
    try std.testing.expectEqualStrings("--worker-only", state.value.extra_args[0]);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "verifier-model") != null);
}

test "unavailable verifier fails real preflight before any worker or durable loop" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const project = try std.fs.path.join(a, &.{ root, "absent.json" });
    defer a.free(project);
    const worker = try loop_config.resolveExecutablePath(a, io, root, "./worker");
    defer a.free(worker);
    const file = try tmp.dir.createFile(io, "worker", .{ .permissions = .executable_file });
    try file.writeStreamingAll(io, "#!/bin/sh\nexit 88\n");
    file.close(io);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const result = try runLoopCommandWithInputs(std.testing.allocator, io, &.{ "task", "--backend-bin", worker, "--verifier-bin=/no/such/verifier" }, &output.writer, &diagnostic.writer, root, &env, null, .{ .project_path = project });
    try std.testing.expectEqual(ExitCode.failure, result);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), "/no/such/verifier") != null);
    var store = try loop_store.Store.init(a, io, root);
    defer store.deinit();
    const ids = try store.listLoopIds();
    defer {
        for (ids) |id| a.free(id);
        a.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 0), ids.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "turn.started") == null);
}

test "CLI resume sandbox replaces saved yolo without reloading config" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    var store = try loop_store.Store.init(a, io, root);
    defer store.deinit();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const initial: loop_store.LoopState = .{ .id = "sandbox-0001", .status = .paused, .backend = .codex, .yolo = true, .verify_enabled = false, .cwd = cwd, .objective = "saved objective", .started_at_ms = 1, .updated_at_ms = 1 };
    try store.createLoop(initial);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var fake = ResumeCliFake{ .allocator = a, .store = &store };
    defer fake.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const code = try runArgsRuntime(std.testing.allocator, &.{ "loop", "resume", initial.id, "--sandbox=workspace-write" }, io, &out.writer, &diagnostic.writer, root, &env, fake.runner());
    try std.testing.expectEqual(ExitCode.ok, code);
    var saved = try store.loadState(initial.id);
    defer saved.deinit();
    try std.testing.expect(!saved.value.yolo);
    try std.testing.expectEqual(loop_options.SandboxPolicy.@"workspace-write", saved.value.sandbox.?);
    try std.testing.expectEqualStrings(initial.objective, saved.value.objective);
}

test "CLI rejects unsupported enabled verifier policy before worker but permits disabled verifier" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |disabled| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        const project = try std.fs.path.join(a, &.{ root, "project.json" });
        defer a.free(project);
        try tmp.dir.writeFile(io, .{ .sub_path = "project.json", .data = "{\"schema_version\":1,\"loop\":{\"verifier\":{\"backend\":\"agy\"}}}" });
        var store = try loop_store.Store.init(a, io, root);
        defer store.deinit();
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var fake = ResumeCliFake{ .allocator = a, .store = &store };
        defer fake.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var diagnostic: std.Io.Writer.Allocating = .init(a);
        defer diagnostic.deinit();
        const args: []const []const u8 = if (disabled) &.{ "task", "--sandbox=workspace-write", "--no-verify" } else &.{ "task", "--sandbox=workspace-write" };
        const code = try runLoopCommandWithInputs(std.testing.allocator, io, args, &out.writer, &diagnostic.writer, root, &env, fake.runner(), .{ .project_path = project });
        try std.testing.expectEqual(if (disabled) ExitCode.ok else ExitCode.failure, code);
        try std.testing.expectEqual(disabled, fake.prompt != null);
        if (!disabled) {
            const ids = try store.listLoopIds();
            defer {
                for (ids) |id| a.free(id);
                a.free(ids);
            }
            try std.testing.expectEqual(@as(usize, 0), ids.len);
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), "agy") != null);
        }
    }
}

const ConfigScriptInput = struct {
    reader: std.Io.Reader,
    interactive: bool = true,

    fn isInteractiveImpl(context: *anyopaque) bool {
        const self: *ConfigScriptInput = @ptrCast(@alignCast(context));
        return self.interactive;
    }

    fn readLineImpl(context: *anyopaque, allocator: std.mem.Allocator) DirectoryAcquireResult {
        const self: *ConfigScriptInput = @ptrCast(@alignCast(context));
        return takeInputLine(allocator, &self.reader);
    }

    fn acquirer(self: *ConfigScriptInput) DirectoryAcquirer {
        return .{
            .context = @ptrCast(self),
            .isInteractiveFn = ConfigScriptInput.isInteractiveImpl,
            .readLineFn = ConfigScriptInput.readLineImpl,
        };
    }
};

const InitialConfigSelector = struct {
    calls: usize = 0,

    fn selectFn(
        context: *anyopaque,
        stdout: *std.Io.Writer,
        title: []const u8,
        choices: []const []const u8,
        initial: usize,
    ) anyerror!usize {
        _ = stdout;
        _ = title;
        _ = choices;
        const self: *InitialConfigSelector = @ptrCast(@alignCast(context));
        self.calls += 1;
        return initial;
    }

    fn selector(self: *InitialConfigSelector) ConfigSelector {
        return .{ .context = @ptrCast(self), .selectFn = InitialConfigSelector.selectFn };
    }
};

test "interactive loop config saves backend model turns and interval" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data =
        \\{"backend":"codex","model":"keep-model","max_turns":5,"verifier":"droid","token_budget":500,"etiquette":{"reminder_every":4}}
        ,
    });
    const config_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(config_path);

    var input: ConfigScriptInput = .{ .reader = .fixed("7\n2\n") };
    var selector: InitialConfigSelector = .{};
    var stdout_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr_buffer: [4096]u8 = undefined;
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runLoopConfigWith(std.testing.allocator, io, &stdout, &stderr, input.acquirer(), selector.selector(), config_path);
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expectEqual(@as(usize, 3), selector.calls);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Saved matcha loop defaults to ") != null);

    const bytes = try tmp.dir.readFileAlloc(io, "loop.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var document = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer document.deinit();
    const object = document.value.object;
    try std.testing.expectEqualStrings("codex", object.get("backend").?.string);
    try std.testing.expectEqualStrings("keep-model", object.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 7), object.get("max_turns").?.integer);
    try std.testing.expectEqualStrings("droid", object.get("verifier").?.string);
    try std.testing.expectEqual(@as(i64, 500), object.get("token_budget").?.integer);
    try std.testing.expectEqual(@as(i64, 2), object.get("etiquette").?.object.get("reminder_every").?.integer);
}

test "etiquette agy CLI replays the 1.5.17 observation fixture" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "transcripts");
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.createDirPath(io, "other/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "other/etiquette/10-rules.md",
        .data = "Follow other rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const transcripts = try std.fs.path.join(a, &.{ repo, relative_root, "transcripts" });
    defer a.free(transcripts);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const other_project = try std.fs.path.join(a, &.{ repo, relative_root, "other" });
    defer a.free(other_project);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "test/etiquette/agy.jsonl",
        a,
        .limited(2 * 1024 * 1024),
    );
    defer a.free(fixture);

    const Expect = struct {
        newSubmissions: ?u32 = null,
        totalSubmissions: ?u32 = null,
    };
    const Step = struct {
        type: []const u8,
        case: ?[]const u8 = null,
        hook: ?[]const u8 = null,
        append: ?[]const u8 = null,
        deleteTranscript: bool = false,
        expect: ?Expect = null,
    };
    const CaseContent = struct {
        name: []u8,
        path: []u8,
        bytes: std.ArrayList(u8) = .empty,
    };

    var cases = std.StringHashMap(CaseContent).init(a);
    defer {
        var key_iterator = cases.keyIterator();
        while (key_iterator.next()) |key| a.free(key.*);
        var iterator = cases.valueIterator();
        while (iterator.next()) |case| {
            a.free(case.name);
            a.free(case.path);
            case.bytes.deinit(a);
        }
        cases.deinit();
    }
    var started = std.StringHashMap(void).init(a);
    defer {
        var key_iterator = started.keyIterator();
        while (key_iterator.next()) |key| a.free(key.*);
        started.deinit();
    }

    const hooks = @import("etiquette/etiquette_hooks.zig");
    var saw_meta = false;
    var processed_steps: usize = 0;

    var line_iterator = std.mem.splitScalar(u8, fixture, '\n');
    while (line_iterator.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var step_arena = std.heap.ArenaAllocator.init(a);
        defer step_arena.deinit();
        const step_allocator = step_arena.allocator();
        var parsed = std.json.parseFromSlice(Step, step_allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.panic("invalid agy fixture line ({s}): {s}", .{ @errorName(err), line });
        };
        defer parsed.deinit();
        const step = parsed.value;
        if (std.mem.eql(u8, step.type, "meta")) {
            var meta = try std.json.parseFromSlice(std.json.Value, step_allocator, line, .{});
            defer meta.deinit();
            const object = meta.value.object;
            try std.testing.expectEqualStrings("agy-hooks", object.get("fixture").?.string);
            try std.testing.expectEqualStrings("1.5.17", object.get("cliVersion").?.string);
            saw_meta = true;
            continue;
        }
        try std.testing.expectEqualStrings("step", step.type);
        const case_name = step.case.?;

        if (!cases.contains(case_name)) {
            const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{case_name});
            errdefer a.free(name);
            const transcript_path = try std.fs.path.join(a, &.{ transcripts, name });
            errdefer a.free(transcript_path);
            try cases.put(try a.dupe(u8, case_name), .{ .name = name, .path = transcript_path });
        }
        const case = cases.getPtr(case_name).?;
        if (step.append) |append| {
            try case.bytes.appendSlice(a, append);
            const relative = try std.fmt.allocPrint(a, "transcripts/{s}", .{case.name});
            defer a.free(relative);
            try tmp.dir.writeFile(io, .{ .sub_path = relative, .data = case.bytes.items });
        }
        if (step.deleteTranscript) {
            const relative = try std.fmt.allocPrint(a, "transcripts/{s}", .{case.name});
            defer a.free(relative);
            tmp.dir.deleteFile(io, relative) catch {};
        }

        var event = try std.json.parseFromSlice(std.json.Value, step_allocator, step.hook.?, .{});
        defer event.deinit();
        const event_object = event.value.object;
        const event_name = event_object.get("hookEventName").?.string;
        const conversation = event_object.get("conversationId").?.string;
        const workspaces = event_object.get("workspacePaths").?.array.items;
        const kind: ?[]const u8 = if (std.mem.eql(u8, event_name, "SessionStart"))
            "session-start"
        else if (std.mem.eql(u8, event_name, "PreInvocation"))
            "pre-invocation"
        else
            null;
        if (kind == null) continue;

        const with_transcript = try std.mem.replaceOwned(u8, step_allocator, step.hook.?, "{{TRANSCRIPT}}", case.path);
        const with_project = try std.mem.replaceOwned(u8, step_allocator, with_transcript, "/work/project", project);
        const payload = try std.mem.replaceOwned(u8, step_allocator, with_project, "/work/other", other_project);
        var hook_run = try runAgyHook(io, &env, state_root, config_path, kind.?, payload);
        defer hook_run.deinit();
        try std.testing.expectEqual(ExitCode.ok, hook_run.code);
        if (std.mem.eql(u8, kind.?, "session-start") and workspaces.len != 1) {
            try std.testing.expect(std.mem.indexOf(u8, hook_run.stderr.written(), "cannot verify a single workspace") != null);
        } else {
            try std.testing.expectEqual(@as(usize, 0), hook_run.stderr.written().len);
        }
        processed_steps += 1;

        const activated = std.mem.eql(u8, kind.?, "session-start") and workspaces.len == 1;
        if (activated) {
            try started.put(try a.dupe(u8, case_name), {});
        }
        const expected = step.expect orelse Expect{};
        const expected_inject: usize = if (std.mem.eql(u8, kind.?, "session-start"))
            (if (activated) 1 else 0)
        else blk: {
            const new = expected.newSubmissions orelse 0;
            const total = expected.totalSubmissions orelse 0;
            const has_state = started.contains(case_name);
            break :blk if (has_state and new > 0 and total >= 3 and total % 2 == 1) 1 else 0;
        };

        var output = try std.json.parseFromSlice(std.json.Value, a, hook_run.stdout.written(), .{});
        defer output.deinit();
        if (expected_inject == 0) {
            try std.testing.expectEqualStrings("{}\n", hook_run.stdout.written());
        } else {
            const steps_value = output.value.object.get("injectSteps") orelse {
                std.debug.panic("expected inject for case {s} kind {s} new={?} total={?}, got {s}", .{
                    case_name,
                    kind.?,
                    expected.newSubmissions,
                    expected.totalSubmissions,
                    hook_run.stdout.written(),
                });
            };
            const steps = steps_value.array.items;
            try std.testing.expectEqual(@as(usize, 1), steps.len);
            const message = steps[0].object.get("systemMessage").?.object.get("systemMessage").?.string;
            if (std.mem.eql(u8, kind.?, "session-start")) {
                try std.testing.expect(std.mem.indexOf(u8, message, "Follow all project etiquette below") != null);
            } else {
                try std.testing.expectEqualStrings(etiquette.reminder_sentence, message);
            }
        }

        if (started.contains(case_name)) {
            const state_path = try hooks.statePathAlloc(a, state_root, hooks.harness_agy, conversation);
            defer a.free(state_path);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
            defer a.free(bytes);
            var state = try std.json.parseFromSlice(hooks.SessionState, a, bytes, .{ .allocate = .alloc_always });
            defer state.deinit();
            if (std.mem.eql(u8, kind.?, "pre-invocation")) {
                try std.testing.expectEqual(expected.totalSubmissions orelse 0, state.value.submissions);
            }
        }
    }

    try std.testing.expect(saw_meta);
    try std.testing.expect(processed_steps >= 8);
}
