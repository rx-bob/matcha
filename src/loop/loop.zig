const std = @import("std");
pub const backend = @import("loop_backend.zig");
pub const etiquette = @import("../etiquette/etiquette.zig");
const loop_config = @import("loop_config.zig");
pub const options = @import("loop_options.zig");
pub const loop_log = @import("loop_log.zig");
const loop_models = @import("loop_models.zig");
const prompts = @import("loop_prompts.zig");
pub const store_mod = @import("loop_store.zig");
const stream = @import("loop_stream.zig");
const loop_summary = @import("loop_summary.zig");

pub const ExitCode = enum { ok, failure };

pub const Services = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *store_mod.Store,
    parent_environment: *const std.process.Environ.Map,
    runner: backend.BackendRunner,
    stdout: *std.Io.Writer,
    stderr: ?*std.Io.Writer = null,
    clock: ?Clock = null,
    sleeper: ?Sleeper = null,
    log_fault: ?loop_log.Pair.Fault = null,
};

pub const Clock = struct {
    context: *anyopaque,
    nowMillisecondsFn: *const fn (context: *anyopaque) u64,

    fn nowMilliseconds(self: Clock) u64 {
        return self.nowMillisecondsFn(self.context);
    }
};

pub const Sleeper = struct {
    context: *anyopaque,
    sleepFn: *const fn (context: *anyopaque, io: std.Io, milliseconds: u64) anyerror!void,

    fn sleep(self: Sleeper, io: std.Io, milliseconds: u64) anyerror!void {
        return self.sleepFn(self.context, io, milliseconds);
    }
};

var active_child_pid: std.atomic.Value(std.posix.pid_t) = .init(-1);
pub var caught_signal: std.atomic.Value(c_int) = .init(0);
extern "c" fn kill(pid: std.posix.pid_t, signal_number: c_int) c_int;

pub fn loopSignalHandler(signal: std.posix.SIG) callconv(.c) void {
    caught_signal.store(@intCast(@backingInt(signal)), .release);
    const pid = active_child_pid.load(.acquire);
    if (pid > 0) _ = kill(-pid, @intCast(@backingInt(signal)));
}

pub const SignalGuard = struct {
    old_interrupt: std.posix.Sigaction,
    old_terminate: std.posix.Sigaction,

    pub fn install() SignalGuard {
        caught_signal.store(0, .release);
        active_child_pid.store(-1, .release);
        const handler: std.posix.Sigaction = .{
            .handler = .{ .handler = loopSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var old_interrupt: std.posix.Sigaction = undefined;
        var old_terminate: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, &handler, &old_interrupt);
        std.posix.sigaction(std.posix.SIG.TERM, &handler, &old_terminate);
        std.debug.assert(caught_signal.load(.acquire) == 0);
        std.debug.assert(active_child_pid.load(.acquire) == -1);
        return .{ .old_interrupt = old_interrupt, .old_terminate = old_terminate };
    }

    pub fn deinit(self: *SignalGuard) void {
        active_child_pid.store(-1, .release);
        std.posix.sigaction(std.posix.SIG.INT, &self.old_interrupt, null);
        std.posix.sigaction(std.posix.SIG.TERM, &self.old_terminate, null);
        std.debug.assert(active_child_pid.load(.acquire) == -1);
    }
};

fn childIdChanged(_: ?*anyopaque, child_id: ?std.process.Child.Id) void {
    if (child_id) |pid| {
        active_child_pid.store(@intCast(pid), .release);
    } else {
        active_child_pid.store(-1, .release);
    }
}

pub fn signalWasCaught() bool {
    return caught_signal.load(.acquire) != 0;
}

pub fn run(services: Services, run_options: options.RunOptions) !ExitCode {
    const allocator = services.allocator;
    const cwd = try std.process.currentPathAlloc(services.io, allocator);
    defer allocator.free(cwd);
    const id = try services.store.generateLoopId(services.allocator);
    defer allocator.free(id);
    const now = nowMilliseconds(services);
    std.debug.assert(id.len > 0);
    const state: store_mod.LoopState = .{
        .schema_version = 2,
        .id = id,
        .status = .active,
        .backend = run_options.backend,
        .backend_bin = run_options.backend_bin,
        .verifier_backend = run_options.verifier,
        .verifier_override_present = run_options.verifier_explicit,
        .verifier_options = run_options.verifier_options,
        .separate_verifier_settings = true,
        .verify_enabled = run_options.verify_enabled,
        .model = run_options.model,
        .reasoning_effort = run_options.reasoning_effort,
        .env = run_options.env,
        .path_prepend = run_options.path_prepend,
        .output_mode = run_options.output_mode,
        .log_dir = run_options.log_dir,
        .yolo = run_options.yolo,
        .sandbox = run_options.sandbox,
        .policy_validation_enabled = true,
        .cwd = cwd,
        .objective = run_options.prompt,
        .started_at_ms = now,
        .updated_at_ms = now,
        .max_turns = run_options.max_turns,
        .token_budget = run_options.token_budget,
        .timeout_seconds = run_options.timeout_seconds,
        .context_mode = run_options.context_mode,
        .compact_threshold_pct = run_options.compact_threshold_pct,
        .context_window = run_options.context_window,
        .turn_timeout_seconds = run_options.turn_timeout_seconds,
        .extra_args = run_options.extra_backend_args,
        .etiquette_interval = run_options.etiquette_reminder_every,
    };
    std.debug.assert(state.id.ptr == id.ptr);
    std.debug.assert(state.id.len == id.len);
    std.debug.assert(state.turns_completed == 0);
    std.debug.assert(state.started_at_ms == now);
    std.debug.assert(state.context_mode == run_options.context_mode);
    std.debug.assert(state.compact_threshold_pct == run_options.compact_threshold_pct);
    std.debug.assert(state.context_window == run_options.context_window);
    std.debug.assert(state.turn_timeout_seconds == run_options.turn_timeout_seconds);
    std.debug.assert(state.consecutive_turn_timeouts == 0);
    std.debug.assert(state.consecutive_verifier_timeouts == 0);
    std.debug.assert(state.last_turn_input_tokens == 0);
    std.debug.assert(state.pending_handoff == null);
    std.debug.assert(!state.last_turn_timed_out);
    preflightRoles(services, state) catch return .failure;
    try services.store.createLoop(services.allocator, state);

    return runExisting(services, run_options, id, false);
}

pub fn resumeLoop(services: Services, id: []const u8, objective: ?[]const u8) !ExitCode {
    return resumeLoopWithOptions(services, id, .{ .objective = objective });
}

pub fn resumeLoopWithPolicy(
    services: Services,
    id: []const u8,
    objective: ?[]const u8,
    sandbox: ?options.SandboxPolicy,
    yolo: bool,
) !ExitCode {
    return resumeLoopWithOptions(services, id, .{
        .objective = objective,
        .sandbox = sandbox,
        .yolo = yolo,
    });
}

pub fn resumeLoopWithOptions(
    services: Services,
    id: []const u8,
    patch: options.ResumeOptions,
) !ExitCode {
    const allocator = services.allocator;
    var loaded = try services.store.loadState(services.allocator, id);
    defer loaded.deinit();
    std.debug.assert(loaded.value.schema_version >= 1);
    std.debug.assert(id.len >= 3);
    std.debug.assert(loaded.value.id.len >= 3);
    var state = loaded.value;
    if (state.status == .complete or state.status == .blocked) return error.LoopCannotResume;
    std.debug.assert(state.status != .complete);
    if (patch.sandbox != null and patch.yolo) {
        if (services.stderr) |writer| {
            try writer.writeAll("Sandbox and yolo cannot be selected together.\n");
        }
        return .failure;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(services.io, a);
    const verifier_disabled = patch.verifier_bin_explicit or
        patch.verifier_model_explicit or
        patch.verifier_reasoning_explicit or
        patch.verifier_backend_explicit or patch.verifier_settings != null;
    if (!state.verify_enabled and verifier_disabled) {
        return invalidResume(services, "verifier override", error.VerificationDisabled);
    }
    for ([_]?[]const u8{ patch.model, patch.verifier_model }) |maybe_model| {
        if (maybe_model) |model| {
            if (std.mem.indexOfScalar(u8, model, 0) != null) {
                return invalidResume(services, "model", error.InvalidModel);
            }
        }
    }
    if (try applyResumePatch(services, &state, patch, a, cwd)) |code| return code;
    if (!std.mem.eql(u8, cwd, state.cwd)) {
        if (services.stderr) |stderr| {
            try stderr.print(
                "Warning: resuming loop {s} from {s}; backend will restore " ++
                    "saved working directory {s}.\n",
                .{ id, cwd, state.cwd },
            );
            try stderr.flush();
        }
    }
    preflightRoles(services, state) catch return .failure;
    if (state.log_dir) |directory| {
        loop_log.validateDestination(a, services.io, directory) catch |err| {
            return invalidResume(services, "--log-dir", err);
        };
    }
    state.status = .active;
    state.last_audit_failure = null;
    if (state.schema_version < 2) state.schema_version = 2;
    std.debug.assert(state.schema_version == 2);
    if (patch.objective) |new_objective| {
        state.objective = new_objective;
        state.blocked_strikes = 0;
        state.objective_update_pending = true;
    }
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(services.allocator, state);
    const run_options = runOptionsFromState(state);
    return runExisting(services, run_options, id, true);
}

pub fn applyResumePatch(
    services: Services,
    state: *store_mod.LoopState,
    patch: options.ResumeOptions,
    a: std.mem.Allocator,
    cwd: []const u8,
) !?ExitCode {
    if (patch.backend_bin) |value| {
        state.backend_bin = loop_config.resolveExecutablePath(
            a,
            services.io,
            cwd,
            value,
        ) catch |err| {
            return try invalidResume(services, "--backend-bin", err);
        };
    }
    if (patch.verifier_backend_explicit) {
        state.verifier_backend = patch.verifier_backend;
        state.verifier_override_present = patch.verifier_backend != null;
    }
    if (patch.verifier_settings) |settings| state.verifier_options = settings;
    if (patch.verifier_bin_explicit) {
        state.verifier_options.backend_bin = patch.verifier_bin;
        state.verifier_options.backend_bin_explicit = true;
    }
    if (patch.verifier_settings != null or patch.verifier_bin_explicit) {
        if (state.verifier_options.backend_bin) |value| {
            state.verifier_options.backend_bin = loop_config.resolveExecutablePath(
                a,
                services.io,
                cwd,
                value,
            ) catch |err| return try invalidResume(services, "--verifier-bin", err);
        }
    }
    if (patch.model_explicit) state.model = patch.model;
    if (patch.verifier_model_explicit) {
        state.verifier_options.model = patch.verifier_model;
        state.verifier_options.model_explicit = true;
    }
    if (patch.reasoning_explicit) state.reasoning_effort = patch.reasoning_effort;
    if (patch.verifier_reasoning_explicit) {
        state.verifier_options.reasoning_effort = patch.verifier_reasoning_effort;
        state.verifier_options.reasoning_explicit = true;
    }
    if (try applyResumeEnvironment(services, state, patch, a, cwd)) |code| return code;
    if (try applyResumeContextSettings(services, state, patch)) |code| return code;
    if (patch.policy_explicit or patch.sandbox != null or patch.yolo) {
        state.policy_validation_enabled = true;
    }
    if (patch.sandbox) |policy| {
        state.sandbox = policy;
        state.yolo = false;
    } else if (patch.yolo) {
        state.sandbox = null;
        state.yolo = true;
    } else if (patch.policy_explicit) {
        state.sandbox = null;
        state.yolo = false;
    }
    return null;
}

fn applyResumeContextSettings(
    services: Services,
    state: *store_mod.LoopState,
    patch: options.ResumeOptions,
) !?ExitCode {
    if (patch.compact_threshold_pct) |percent| {
        if (!options.validCompactThreshold(percent)) {
            return try invalidResume(services, "--compact-threshold", error.InvalidLimit);
        }
    }
    if (patch.context_window) |tokens| {
        if (tokens == 0) {
            return try invalidResume(services, "--context-window", error.InvalidLimit);
        }
    }
    if (patch.turn_timeout_seconds) |seconds| {
        if (seconds == 0) {
            return try invalidResume(services, "--turn-timeout", error.InvalidLimit);
        }
    }
    if (patch.context_mode) |mode| {
        if (state.context_mode != mode) {
            state.worker_context_restart_pending =
                mode == .@"continue" and state.turns_completed > 0;
            state.etiquette_submissions = 0;
        }
        state.context_mode = mode;
    }
    if (patch.compact_threshold_explicit) {
        state.compact_threshold_pct = patch.compact_threshold_pct;
    }
    if (patch.context_window_explicit) state.context_window = patch.context_window;
    if (patch.turn_timeout_explicit) {
        state.turn_timeout_seconds = patch.turn_timeout_seconds;
    }
    if (state.context_mode == .fresh) {
        state.worker_session_id = null;
        state.last_turn_input_tokens = 0;
        state.pending_handoff = null;
    }
    std.debug.assert(state.context_mode == .@"continue" or state.context_mode == .fresh);
    std.debug.assert(state.context_mode != .fresh or state.worker_session_id == null);
    std.debug.assert(state.context_mode != .fresh or state.last_turn_input_tokens == 0);
    std.debug.assert(state.compact_threshold_pct == null or
        options.validCompactThreshold(state.compact_threshold_pct.?));
    std.debug.assert(state.context_window == null or state.context_window.? > 0);
    std.debug.assert(state.turn_timeout_seconds == null or state.turn_timeout_seconds.? > 0);
    return null;
}

fn applyResumeEnvironment(
    services: Services,
    state: *store_mod.LoopState,
    patch: options.ResumeOptions,
    a: std.mem.Allocator,
    cwd: []const u8,
) !?ExitCode {
    std.debug.assert(cwd.len > 0);
    if (patch.env_replace) state.env = &.{};
    for (patch.env_files) |file| {
        const resolved = try std.fs.path.resolve(a, &.{ cwd, file });
        std.debug.assert(resolved.len > 0);
        const diagnostic = services.stderr orelse services.stdout;
        loop_config.applyEnvFile(
            a,
            services.io,
            &state.env,
            resolved,
            diagnostic,
        ) catch return .failure;
    }
    for (patch.env) |entry| {
        loop_config.mergeEnv(a, &state.env, entry) catch |err| {
            return try invalidResume(services, "--env", err);
        };
    }
    if (patch.path_prepend_explicit) {
        state.path_prepend = loop_config.resolvePaths(
            a,
            services.io,
            cwd,
            patch.path_prepend,
        ) catch |err| return try invalidResume(services, "--path-prepend", err);
        std.debug.assert(state.path_prepend.len == patch.path_prepend.len);
    }
    if (patch.log_dir) |value| {
        state.log_dir = std.fs.path.resolve(a, &.{ cwd, value }) catch |err| {
            return try invalidResume(services, "--log-dir", err);
        };
    } else if (patch.log_dir_explicit) {
        state.log_dir = null;
    }
    return null;
}

fn invalidResume(services: Services, flag: []const u8, err: anyerror) !ExitCode {
    std.debug.assert(flag.len > 0);
    if (services.stderr) |writer| {
        try writer.print("Invalid resume setting {s}: {s}\n", .{ flag, @errorName(err) });
        try writer.flush();
    }
    return .failure;
}

pub fn runOptionsFromState(state: store_mod.LoopState) options.RunOptions {
    std.debug.assert(state.schema_version >= 1);
    std.debug.assert(state.id.len >= 3);
    std.debug.assert(state.etiquette_interval > 0);
    std.debug.assert(state.context_mode == .@"continue" or state.context_mode == .fresh);
    std.debug.assert(state.compact_threshold_pct == null or
        options.validCompactThreshold(state.compact_threshold_pct.?));
    return .{
        .backend = state.backend,
        .backend_bin = state.backend_bin,
        .verifier = state.verifier_backend,
        .verifier_explicit = state.verifier_override_present or state.verifier_backend != null,
        .verifier_options = state.verifier_options,
        .verify_enabled = state.verify_enabled,
        .model = state.model,
        .reasoning_effort = state.reasoning_effort,
        .env = state.env,
        .path_prepend = state.path_prepend,
        .yolo = state.yolo,
        .sandbox = state.sandbox,
        .max_turns = state.max_turns,
        .token_budget = state.token_budget,
        .timeout_seconds = state.timeout_seconds,
        .context_mode = state.context_mode,
        .context_mode_explicit = state.context_mode != .@"continue",
        .compact_threshold_pct = state.compact_threshold_pct,
        .compact_threshold_explicit = state.compact_threshold_pct != null,
        .context_window = state.context_window,
        .context_window_explicit = state.context_window != null,
        .turn_timeout_seconds = state.turn_timeout_seconds,
        .turn_timeout_explicit = state.turn_timeout_seconds != null,
        .output_mode = state.output_mode,
        .log_dir = state.log_dir,
        .prompt = state.objective,
        .extra_backend_args = state.extra_args,
        .etiquette_reminder_every = state.etiquette_interval,
    };
}

pub fn roleSettings(state: store_mod.LoopState, role: store_mod.TurnRole) backend.BackendOptions {
    const selected = if (role == .verifier)
        state.verifier_backend orelse state.backend
    else
        state.backend;
    const same_backend = selected == state.backend;
    std.debug.assert(role == .verifier or selected == state.backend);
    std.debug.assert(same_backend == (selected == state.backend));
    const worker: backend.BackendOptions = .{
        .backend = selected,
        .backend_bin = if (same_backend) state.backend_bin else null,
        .model = state.model,
        .reasoning_effort = state.reasoning_effort,
        .yolo = state.yolo,
        .sandbox = state.sandbox,
        .legacy_policy_passthrough = !state.policy_validation_enabled,
        .extra_args = state.extra_args,
    };
    if (role == .worker or role == .handoff) return worker;
    std.debug.assert(role == .verifier);
    const verifier = state.verifier_options;
    return .{
        .backend = selected,
        .backend_bin = if (verifier.backend_bin_explicit)
            verifier.backend_bin
        else if (same_backend)
            state.backend_bin
        else
            null,
        .model = if (verifier.model_explicit)
            verifier.model
        else if (same_backend or !state.separate_verifier_settings)
            state.model
        else
            null,
        .reasoning_effort = if (verifier.reasoning_explicit)
            verifier.reasoning_effort
        else if (same_backend)
            state.reasoning_effort
        else
            null,
        .yolo = state.yolo,
        .sandbox = state.sandbox,
        .legacy_policy_passthrough = !state.policy_validation_enabled,
        .extra_args = if (verifier.args_explicit or state.separate_verifier_settings)
            verifier.args
        else
            state.extra_args,
    };
}

fn preflightRoles(services: Services, state: store_mod.LoopState) !void {
    for ([_]store_mod.TurnRole{ .worker, .verifier }) |role| {
        if (role == .verifier and !state.verify_enabled) continue;
        backend.validatePolicy(roleSettings(state, role), services.stderr) catch |err| {
            if (services.stderr) |writer| {
                try writer.print("Cannot start {s}: {s}\n", .{ @tagName(role), @errorName(err) });
            }
            return err;
        };
    }
    var environment = try backend.buildChildEnvironmentConfigured(
        services.allocator,
        services.io,
        services.parent_environment,
        state.id,
        state.env,
        state.path_prepend,
    );
    defer environment.deinit();
    std.debug.assert(environment.map.get("MATCHA_LOOP_ID") != null);
    std.debug.assert(state.schema_version >= 1);
    std.debug.assert(state.id.len >= 3);
    for ([_]store_mod.TurnRole{ .worker, .verifier }) |role| {
        if (role == .verifier and !state.verify_enabled) continue;
        std.debug.assert(role == .worker or state.verify_enabled);
        services.runner.preflight(.{
            .allocator = services.allocator,
            .io = services.io,
            .config = roleSettings(state, role),
            .environ_map = &environment.map,
            .cwd = state.cwd,
            .diagnostics = services.stderr,
        }) catch |err| {
            if (services.stderr) |writer| {
                try writer.print("Cannot start {s}: {s}\n", .{ @tagName(role), @errorName(err) });
            }
            return err;
        };
    }
}

pub fn runExisting(
    services: Services,
    run_options: options.RunOptions,
    id: []const u8,
    is_resume: bool,
) !ExitCode {
    const allocator = services.allocator;
    std.debug.assert(id.len > 0);
    var model_catalog: ?loop_models.Catalog = null;
    defer if (model_catalog) |*catalog| catalog.deinit(allocator);
    const needs_context_window = run_options.context_mode == .@"continue" and
        run_options.compact_threshold_pct != null;
    if (needs_context_window and run_options.context_window == null and
        run_options.backend == .codex)
    {
        model_catalog = try loop_models.load(
            allocator,
            services.io,
            run_options.backend,
            run_options.backend_bin,
        );
    }
    const resolved_context_window: ?loop_models.ResolvedContextWindow = if (needs_context_window)
        loop_models.resolveContextWindow(
            run_options.context_window,
            if (model_catalog) |*catalog| catalog else null,
            run_options.model,
        )
    else
        null;
    if (resolved_context_window) |resolved| {
        if (resolved.source == .fallback) {
            const writer = services.stderr orelse services.stdout;
            try writer.print(
                "Context window metadata unavailable; using 300000-token fallback.\n",
                .{},
            );
            try writer.flush();
        }
    }
    var open_failure: ?loop_log.OpenFailure = null;
    defer if (open_failure) |failure| failure.deinit(allocator);
    var log_pair: ?loop_log.Pair = if (run_options.log_dir) |directory|
        loop_log.openWithReport(
            allocator,
            services.io,
            directory,
            id,
            services.log_fault,
            &open_failure,
        ) catch |err| {
            if (open_failure) |failure| {
                return auditStop(services, id, failure.path, failure.operation, failure.cause);
            }
            return auditStop(services, id, directory, "open log pair", err);
        }
    else
        null;
    defer if (log_pair) |*pair| pair.deinit(allocator, services.io);
    if (log_pair) |*pair| {
        var snapshot = try services.store.loadState(services.allocator, id);
        defer snapshot.deinit();
        snapshot.value.last_invocation_id = pair.invocation_id;
        try services.store.saveState(services.allocator, snapshot.value);
        const kind = if (is_resume) "resume" else "start";
        pair.record(allocator, services.io, id, kind, "invocation started") catch |err| {
            return auditStopPair(services, id, run_options.log_dir.?, pair, err);
        };
        if (services.stderr) |stderr| {
            try stderr.print(
                "Loop logs: {s}/{s}.log and {s}/{s}.jsonl\n",
                .{
                    run_options.log_dir.?,
                    pair.invocation_id,
                    run_options.log_dir.?,
                    pair.invocation_id,
                },
            );
            try stderr.flush();
        }
    }
    const exit_code = runExistingBody(
        services,
        run_options,
        id,
        &log_pair,
        resolved_context_window,
    ) catch |err| {
        if (log_pair) |*pair| {
            if (pair.failure != null) {
                return auditStopPair(services, id, run_options.log_dir.?, pair, err);
            }
        }
        return err;
    };
    if (log_pair) |*pair| {
        var final_state = try services.store.loadState(services.allocator, id);
        defer final_state.deinit();
        const status = @tagName(final_state.value.status);
        pair.record(allocator, services.io, id, "final", status) catch |err| {
            return auditStopPair(services, id, run_options.log_dir.?, pair, err);
        };
        pair.sync(services.io, .final_sync) catch |err| {
            return auditStopPair(services, id, run_options.log_dir.?, pair, err);
        };
    }
    return exit_code;
}

fn auditStopPair(
    services: Services,
    id: []const u8,
    directory: []const u8,
    pair: *loop_log.Pair,
    err: anyerror,
) !ExitCode {
    std.debug.assert(directory.len > 0);
    std.debug.assert(pair.invocation_id.len > 0);
    std.debug.assert(id.len >= 3);
    if (pair.failure) |failure| {
        const path = try std.fmt.allocPrint(
            services.allocator,
            "{s}/{s}{s}",
            .{ directory, pair.invocation_id, failure.path },
        );
        defer services.allocator.free(path);
        return auditStop(services, id, path, failure.operation, failure.cause);
    }
    return auditStop(services, id, directory, "logging", err);
}

fn auditStop(
    services: Services,
    id: []const u8,
    path: []const u8,
    operation: []const u8,
    cause: anyerror,
) !ExitCode {
    std.debug.assert(path.len > 0);
    std.debug.assert(operation.len > 0);
    std.debug.assert(id.len >= 3);
    if (services.stderr) |writer| {
        try writer.print(
            "Audit logging failed: {s} ({s}: {s}).\n",
            .{ path, operation, @errorName(cause) },
        );
        try writer.flush();
    }
    var loaded = services.store.loadState(services.allocator, id) catch |err| {
        if (services.stderr) |writer| {
            try writer.print(
                "Cannot save resumable loop {s}: {s}\n",
                .{ id, @errorName(err) },
            );
        }
        return .failure;
    };
    defer loaded.deinit();
    var state = loaded.value;
    state.status = .paused;
    state.updated_at_ms = nowMilliseconds(services);
    const diagnostic = try std.fmt.allocPrint(
        services.allocator,
        "{s} ({s}: {s})",
        .{ path, operation, @errorName(cause) },
    );
    defer services.allocator.free(diagnostic);
    std.debug.assert(diagnostic.len > 0);
    state.last_audit_failure = diagnostic;
    services.store.saveState(services.allocator, state) catch |err| {
        if (services.stderr) |writer| {
            try writer.print("Cannot save resumable loop {s}: {s}\n", .{ id, @errorName(err) });
            try writer.flush();
        }
        return .failure;
    };
    if (services.stderr) |writer| {
        try writer.print("Resume: matcha loop resume {s}\n", .{id});
        try writer.flush();
    }
    return .failure;
}

fn runExistingBody(
    services: Services,
    run_options: options.RunOptions,
    id: []const u8,
    log_pair: *?loop_log.Pair,
    resolved_context_window: ?loop_models.ResolvedContextWindow,
) !ExitCode {
    const allocator = services.allocator;
    std.debug.assert(id.len > 0);
    std.debug.assert(id.len >= 3);
    var signal_guard = SignalGuard.install();
    defer signal_guard.deinit();
    var initial_state = try services.store.loadState(services.allocator, id);
    defer initial_state.deinit();
    const elapsed_base_seconds = (nowMilliseconds(services) -|
        initial_state.value.started_at_ms) / 1000;
    var presenter = stream.Presenter.init(
        services.stdout,
        run_options.output_mode,
        id,
        run_options.backend,
    );
    presenter.configureStatus(
        services.io,
        run_options.model,
        run_options.max_turns,
        elapsed_base_seconds,
        initial_state.value.context_mode,
        initial_state.value.compact_threshold_pct,
        if (resolved_context_window) |window| window.tokens else null,
        initial_state.value.turn_timeout_seconds,
        initial_state.value.last_turn_input_tokens,
    );
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(presenter.loop_id.len == id.len);
    defer presenter.deinit(allocator);
    try presenter.loopStarted(allocator);
    return runTurnLoop(
        services,
        allocator,
        run_options,
        id,
        &presenter,
        log_pair,
        resolved_context_window,
    );
}

fn runTurnLoop(
    services: Services,
    allocator: std.mem.Allocator,
    run_options: options.RunOptions,
    id: []const u8,
    presenter: *stream.Presenter,
    log_pair: *?loop_log.Pair,
    resolved_context_window: ?loop_models.ResolvedContextWindow,
) !ExitCode {
    var verifier_unconfirmed_attempts: u8 = 0;
    std.debug.assert(id.len > 0);
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(log_pair.* == null or log_pair.*.?.invocation_id.len > 0);
    if (run_options.context_mode == .@"continue") {
        std.debug.assert(
            (run_options.compact_threshold_pct == null) == (resolved_context_window == null),
        );
    } else {
        std.debug.assert(resolved_context_window == null);
    }
    var budget_wrapup_done = false;
    while (true) {
        var loaded = try services.store.loadState(services.allocator, id);
        const current = loaded.value;
        defer loaded.deinit();
        std.debug.assert(current.id.len >= 3);

        if (try preTurnExit(
            services,
            presenter,
            id,
            current,
            budget_wrapup_done,
        )) |code| return code;
        const budget_reason = if (current.status == .active and current.turns_completed > 0)
            reachedBudget(services, current)
        else
            null;
        const is_budget_wrapup = budget_reason != null and !budget_wrapup_done;
        if (is_budget_wrapup) budget_wrapup_done = true;

        const plan = planTurn(&current, is_budget_wrapup);
        if (try missingWorkerSession(services, id, current, plan)) return .failure;

        const prompt_work = try preparePromptWork(
            services,
            allocator,
            run_options,
            current,
            plan,
            id,
        );
        defer allocator.free(prompt_work.prompt);

        const work = TurnWork{
            .services = services,
            .presenter = presenter,
            .id = id,
            .log_pair = log_pair,
            .current = current,
            .plan = plan,
            .session_active = prompt_work.session_active,
            .session_prior = prompt_work.session_prior,
            .previous_status = current.status,
            .blocked_strikes_before = current.blocked_strikes,
            .resolved_context_window = resolved_context_window,
        };
        const executed = try executeTurnWork(&work, prompt_work.prompt);
        switch (executed) {
            .finished => |code| return code,
            .retry => |retry| {
                const attempts = &verifier_unconfirmed_attempts;
                if (try applyRetry(&work, retry.run, retry.elapsed_ms, attempts)) |code| {
                    return code;
                }
            },
        }
    }
}

fn missingWorkerSession(
    services: Services,
    id: []const u8,
    current: store_mod.LoopState,
    plan: TurnPlan,
) !bool {
    std.debug.assert(id.len > 0);
    if (plan.role != .worker or current.turns_completed == 0) return false;
    if (current.context_mode == .fresh) return false;
    if (startsNewWorkerContext(current)) return false;
    std.debug.assert(plan.role == .worker or current.turns_completed == 0);
    std.debug.assert(current.turns_completed > 0);
    if (plan.session_id != null) return false;
    try services.stdout.print(
        "Loop {s} cannot continue: backend did not provide a worker session ID.\n",
        .{id},
    );
    try services.stdout.flush();
    return true;
}

fn preTurnExit(
    services: Services,
    presenter: *stream.Presenter,
    id: []const u8,
    current: store_mod.LoopState,
    budget_wrapup_done: bool,
) !?ExitCode {
    std.debug.assert(id.len > 0);
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(current.id.len >= 3);
    if (try terminalExit(services, presenter, current, budget_wrapup_done)) |code| {
        return code;
    }
    if (current.status == .active and current.turns_completed > 0 and budget_wrapup_done) {
        var limited = current;
        const code = try finishBudgetLimited(services, presenter, &limited, .wrapup_recorded);
        return code;
    }
    if (signalWasCaught()) {
        const code = try pauseLoop(services, presenter, id, "Loop paused by SIGINT or SIGTERM.");
        return code;
    }
    return null;
}

fn applyRetry(
    work: *const TurnWork,
    retry_run: RetryRun,
    elapsed_ms: u64,
    verifier_unconfirmed_attempts: *u8,
) !?ExitCode {
    std.debug.assert(retry_run.result != null);
    std.debug.assert(work.plan.turn_number > 0);
    std.debug.assert(retry_run.exhausted or retry_run.interrupted or retry_run.result != null);
    var result = retry_run.result.?;
    defer result.deinit();
    return applyTurnResult(
        work,
        retry_run,
        &result,
        elapsed_ms,
        verifier_unconfirmed_attempts,
    );
}

const TurnPlan = struct {
    role: store_mod.TurnRole,
    turn_number: u32,
    execution: backend.BackendOptions,
    turn_backend: backend.BackendKind,
    session_id: ?[]const u8,
    prompt_kind: prompts.PromptKind,
    is_budget_wrapup: bool,
};

const PromptWork = struct {
    prompt: []u8,
    session_active: bool,
    session_prior: u32,
};

const TurnWork = struct {
    services: Services,
    presenter: *stream.Presenter,
    id: []const u8,
    log_pair: *?loop_log.Pair,
    current: store_mod.LoopState,
    plan: TurnPlan,
    session_active: bool,
    session_prior: u32,
    previous_status: store_mod.LoopStatus,
    blocked_strikes_before: u8,
    resolved_context_window: ?loop_models.ResolvedContextWindow,
};

const ExecutedTurn = union(enum) {
    finished: ExitCode,
    retry: struct {
        run: RetryRun,
        elapsed_ms: u64,
    },
};

fn terminalExit(
    services: Services,
    presenter: *stream.Presenter,
    current: store_mod.LoopState,
    budget_wrapup_done: bool,
) !?ExitCode {
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(current.id.len >= 3);
    switch (current.status) {
        .complete => {
            std.debug.assert(current.status == .complete);
            if (budget_wrapup_done and !current.verify_enabled) {
                var limited = current;
                return try finishBudgetLimited(
                    services,
                    presenter,
                    &limited,
                    .unverified_completion,
                );
            }
            const outcome = current.completion_summary orelse
                "Loop completed and verification passed.";
            try finishLoop(
                services,
                presenter,
                current.status,
                current.turns_completed,
                current.tokens_used,
                outcome,
            );
            return .ok;
        },
        .blocked => {
            const outcome = current.last_blocker_summary orelse
                "Loop reached the blocker limit.";
            try finishLoop(
                services,
                presenter,
                current.status,
                current.turns_completed,
                current.tokens_used,
                outcome,
            );
            return .failure;
        },
        .paused, .budget_limited => {
            try finishLoop(
                services,
                presenter,
                current.status,
                current.turns_completed,
                current.tokens_used,
                "Loop is not active.",
            );
            return .failure;
        },
        .active, .verifying => return null,
    }
}

fn startsNewWorkerContext(current: store_mod.LoopState) bool {
    return current.pending_handoff != null or
        (current.worker_session_id == null and
            (current.worker_context_restart_pending or current.last_turn_timed_out));
}

fn planTurn(current: *const store_mod.LoopState, is_budget_wrapup: bool) TurnPlan {
    std.debug.assert(current.status == .active or current.status == .verifying);
    std.debug.assert(current.id.len > 0);
    const role: store_mod.TurnRole = if (current.status == .verifying) .verifier else .worker;
    const execution = roleSettings(current.*, role);
    const fresh_worker = role == .worker and current.context_mode == .fresh;
    const prompt_kind: prompts.PromptKind = if (role == .verifier)
        .verifier
    else if (current.objective_update_pending)
        .objective_updated
    else if (is_budget_wrapup)
        .budget_limit
    else if (current.turns_completed == 0)
        .initial
    else if (fresh_worker or startsNewWorkerContext(current.*))
        .fresh
    else
        .continuation;
    std.debug.assert(current.turns_completed +| 1 > 0);
    std.debug.assert(prompt_kind != .verifier or role == .verifier);
    std.debug.assert(!is_budget_wrapup or role == .worker);
    std.debug.assert(prompt_kind != .fresh or role == .worker);
    const session_id: ?[]const u8 = if (role == .worker and !fresh_worker and
        current.pending_handoff == null)
        current.worker_session_id
    else
        null;
    return .{
        .role = role,
        .turn_number = current.turns_completed +| 1,
        .execution = execution,
        .turn_backend = execution.backend,
        .session_id = session_id,
        .prompt_kind = prompt_kind,
        .is_budget_wrapup = is_budget_wrapup,
    };
}

const EtiquetteDecision = struct {
    text: ?[]const u8,
    block: ?[]u8,
    active: bool,
    initialized: bool,
    interval: u32,
    prior: u32,
    changed: bool,
};

fn decideEtiquette(
    services: Services,
    allocator: std.mem.Allocator,
    run_options: options.RunOptions,
    current: store_mod.LoopState,
    plan: TurnPlan,
) !EtiquetteDecision {
    const active = current.etiquette_active;
    var decision = EtiquetteDecision{
        .text = null,
        .block = null,
        .active = active,
        .initialized = current.etiquette_initialized or active,
        .interval = if (active)
            current.etiquette_interval
        else
            run_options.etiquette_reminder_every,
        .prior = if (active) current.etiquette_submissions else 0,
        .changed = false,
    };
    if (decision.interval == 0) decision.interval = etiquette.default_reminder_every;
    std.debug.assert(decision.interval > 0);
    std.debug.assert(plan.turn_number > 0);
    errdefer if (decision.block) |block| allocator.free(block);
    if (plan.role == .verifier) {
        decision.block = try etiquette.loadBlock(
            allocator,
            services.io,
            current.cwd,
            services.stderr,
        );
        decision.text = decision.block;
        return decision;
    }
    if (plan.is_budget_wrapup) return decision;
    if (!decision.initialized) {
        decision.block = try etiquette.loadBlock(
            allocator,
            services.io,
            current.cwd,
            services.stderr,
        );
        decision.initialized = true;
        decision.interval = run_options.etiquette_reminder_every;
        if (decision.interval == 0) decision.interval = etiquette.default_reminder_every;
        decision.changed = true;
        if (decision.block != null) {
            decision.active = true;
            decision.prior = 0;
        }
    }
    if (!decision.active) return decision;
    if (plan.role == .worker and current.context_mode == .fresh) {
        if (decision.block == null) {
            decision.block = try etiquette.loadBlock(
                allocator,
                services.io,
                current.cwd,
                services.stderr,
            );
        }
        decision.text = decision.block;
        std.debug.assert(!decision.active or decision.initialized);
        return decision;
    }
    switch (etiquette.deliveryFor(decision.prior, decision.interval)) {
        .startup => {
            if (decision.block == null) {
                decision.block = try etiquette.loadBlock(
                    allocator,
                    services.io,
                    current.cwd,
                    services.stderr,
                );
            }
            decision.text = decision.block;
        },
        .reminder => decision.text = etiquette.reminder_sentence,
        .none => {},
    }
    std.debug.assert(!decision.active or decision.initialized);
    return decision;
}

fn preparePromptWork(
    services: Services,
    allocator: std.mem.Allocator,
    run_options: options.RunOptions,
    current: store_mod.LoopState,
    plan: TurnPlan,
    id: []const u8,
) !PromptWork {
    const decision = try decideEtiquette(services, allocator, run_options, current, plan);
    defer if (decision.block) |block| allocator.free(block);
    if (decision.changed) {
        try persistEtiquetteSnapshot(services, id, .{
            .active = decision.active,
            .initialized = decision.initialized,
            .interval = decision.interval,
            .submissions = decision.prior,
        });
    }
    const prompt = try prompts.renderPrompt(
        allocator,
        plan.prompt_kind,
        promptContext(services, current, plan.turn_number, decision.text),
    );
    std.debug.assert(prompt.len > 0);
    std.debug.assert(plan.turn_number > 0);
    std.debug.assert(decision.interval > 0);
    return .{
        .prompt = prompt,
        .session_active = decision.active,
        .session_prior = decision.prior,
    };
}

fn turnLogContext(plan: TurnPlan) loop_log.Pair.Context {
    std.debug.assert(plan.turn_number > 0);
    std.debug.assert(plan.session_id == null or
        plan.role == .worker or
        plan.role == .handoff);
    return .{
        .turn = plan.turn_number,
        .role = @tagName(plan.role),
        .backend = @tagName(plan.turn_backend),
    };
}

fn loggedSessionId(
    plan: *const TurnPlan,
    state: *const store_mod.LoopState,
    result: *const backend.TurnExecutionResult,
) ?[]const u8 {
    std.debug.assert(plan.turn_number > 0);
    std.debug.assert(state.id.len > 0);
    if (plan.role != .worker) return result.session_id;
    if (state.context_mode == .fresh) return result.session_id;
    return state.worker_session_id;
}

fn executeTurnWork(work: *const TurnWork, prompt: []const u8) !ExecutedTurn {
    const services = work.services;
    const plan = work.plan;
    const current = work.current;
    const allocator = services.allocator;
    const id = work.id;
    const loop_dir = try std.fmt.allocPrint(
        allocator,
        "{s}{c}{s}",
        .{ services.store.root, std.Io.Dir.path.sep, id },
    );
    std.debug.assert(id.len > 0);
    std.debug.assert(plan.turn_number > 0);
    std.debug.assert(loop_dir.len > services.store.root.len);
    defer allocator.free(loop_dir);
    const prompt_file = try std.fmt.allocPrint(
        allocator,
        "{s}{c}current_prompt.md",
        .{ loop_dir, std.Io.Dir.path.sep },
    );
    defer allocator.free(prompt_file);
    var argv = try backend.buildArgv(
        allocator,
        plan.execution,
        loop_dir,
        plan.session_id,
        prompt_file,
    );
    defer argv.deinit();
    var child_environment = try backend.buildChildEnvironmentConfigured(
        allocator,
        services.io,
        services.parent_environment,
        id,
        current.env,
        current.path_prepend,
    );
    defer child_environment.deinit();
    return executePreparedTurn(work, prompt, loop_dir, &argv, &child_environment);
}

fn executePreparedTurn(
    work: *const TurnWork,
    prompt: []const u8,
    loop_dir: []const u8,
    argv: *const backend.Argv,
    child_environment: *const backend.ChildEnvironment,
) !ExecutedTurn {
    const services = work.services;
    const plan = work.plan;
    const current = work.current;
    const allocator = services.allocator;
    const id = work.id;
    const started_ms = nowMilliseconds(services);
    std.debug.assert(id.len > 0);
    std.debug.assert(prompt.len > 0);
    std.debug.assert(loop_dir.len > 0);
    std.debug.assert(plan.turn_number > 0);
    try work.presenter.configureExecution(
        allocator,
        plan.role,
        plan.execution.backend,
        plan.execution.model,
    );
    try work.presenter.turnStarted(allocator, plan.turn_number, plan.role, current.tokens_used);
    const log_context = turnLogContext(plan);
    if (work.log_pair.*) |*pair| {
        try pair.recordContext(
            services.allocator,
            services.io,
            id,
            log_context,
            "turn_start",
            "backend turn started",
        );
    }
    var persist_context = PersistSessionContext{
        .allocator = allocator,
        .store = services.store,
        .loop_id = id,
    };
    var event_context = stream.Presenter.EventContext{
        .presenter = work.presenter,
        .allocator = allocator,
    };
    const request = buildTurnRequest(
        work,
        prompt,
        argv,
        child_environment,
        loop_dir,
        log_context,
        &persist_context,
        &event_context,
    );
    const active_pair: ?*loop_log.Pair = if (work.log_pair.*) |*pair| pair else null;
    const retry_result = runWithRetries(
        services,
        request,
        active_pair,
        log_context,
        plan.role != .handoff,
    ) catch |err| {
        return turnFailure(work, err);
    };
    if (retry_result.interrupted and retry_result.result == null) {
        return .{ .finished = try pauseLoop(
            services,
            work.presenter,
            id,
            "Loop paused by SIGINT or SIGTERM during retry backoff.",
        ) };
    }
    try work.presenter.checkError();
    const elapsed_ms = nowMilliseconds(services) -| started_ms;
    return .{ .retry = .{ .run = retry_result, .elapsed_ms = elapsed_ms } };
}

fn buildTurnRequest(
    work: *const TurnWork,
    prompt: []const u8,
    argv: *const backend.Argv,
    child_environment: *const backend.ChildEnvironment,
    loop_dir: []const u8,
    log_context: loop_log.Pair.Context,
    persist_context: *PersistSessionContext,
    event_context: *stream.Presenter.EventContext,
) backend.TurnRequest {
    const services = work.services;
    const plan = work.plan;
    std.debug.assert(work.id.len > 0);
    std.debug.assert(prompt.len > 0);
    std.debug.assert(loop_dir.len > 0);
    const timeout_ms: ?u64 = if (work.current.turn_timeout_seconds) |seconds|
        seconds *| 1000
    else
        null;
    std.debug.assert(timeout_ms == null or timeout_ms.? > 0);
    var request = backend.TurnRequest{
        .allocator = services.allocator,
        .io = services.io,
        .backend = plan.turn_backend,
        .argv = argv.items,
        .environ_map = &child_environment.map,
        .loop_id = work.id,
        .loop_dir = loop_dir,
        .prompt = prompt,
        .cwd = .{ .path = work.current.cwd },
        .event_context = event_context,
        .event_handler = stream.Presenter.eventHandler,
        .child_context = null,
        .on_child_id = childIdChanged,
        .diagnostics = services.stderr,
        .log_pair = if (work.log_pair.*) |*pair| pair else null,
        .log_context = log_context,
        .timeout_ms = timeout_ms,
    };
    if (plan.role == .worker and work.current.context_mode != .fresh) {
        request.session_context = persist_context;
        request.on_session_id = PersistSessionContext.persist;
    }
    std.debug.assert(request.argv.len == argv.items.len);
    std.debug.assert(plan.session_id == null or request.on_session_id != null or
        plan.role == .handoff);
    return request;
}

fn turnFailure(work: *const TurnWork, err: anyerror) !ExecutedTurn {
    const services = work.services;
    const id = work.id;
    std.debug.assert(id.len > 0);
    std.debug.assert(work.plan.turn_number > 0);
    if (work.log_pair.*) |*pair| {
        if (pair.failure != null) return error.AuditLogFailure;
    }
    if (signalWasCaught()) {
        return .{ .finished = try pauseLoop(
            services,
            work.presenter,
            id,
            "Loop paused by SIGINT or SIGTERM.",
        ) };
    }
    if (work.plan.is_budget_wrapup) {
        var limited = work.current;
        return .{ .finished = try finishBudgetLimited(
            services,
            work.presenter,
            &limited,
            .wrapup_failed,
        ) };
    }
    try services.stdout.print("Loop {s} backend turn failed: {s}\n", .{ id, @errorName(err) });
    try services.stdout.flush();
    return .{ .finished = .failure };
}

fn applyTurnResult(
    work: *const TurnWork,
    retry: RetryRun,
    result: *const backend.TurnExecutionResult,
    elapsed_ms: u64,
    verifier_unconfirmed_attempts: *u8,
) !?ExitCode {
    const services = work.services;
    const plan = work.plan;
    std.debug.assert(work.id.len > 0);
    std.debug.assert(plan.turn_number > 0);
    var after_turn_parsed = try services.store.loadState(services.allocator, work.id);
    defer after_turn_parsed.deinit();
    var after_turn = after_turn_parsed.value;
    after_turn.turns_completed +|= 1;
    after_turn.tokens_used +|= result.tokens_used;
    const log_context = turnLogContext(plan);
    try logTurnCompletion(
        services,
        work,
        log_context,
        result,
        after_turn.tokens_used,
        after_turn.status,
    );
    after_turn.updated_at_ms = nowMilliseconds(services);
    if (plan.role == .worker) after_turn.objective_update_pending = false;
    if (plan.role == .worker) after_turn.last_turn_input_tokens = result.last_input_tokens;
    std.debug.assert(!after_turn.objective_update_pending or plan.role != .worker);
    if (plan.role == .worker and after_turn.status == .active) {
        if (after_turn.blocked_strikes == work.blocked_strikes_before) {
            after_turn.blocked_strikes = 0;
            after_turn.last_blocker_summary = null;
        }
    }
    const interrupted = retry.interrupted or result.was_interrupted;
    if (result.timed_out and !interrupted) {
        return try recordTurnTimeout(work, &after_turn, result, elapsed_ms);
    }
    if (plan.role == .worker) {
        after_turn.consecutive_turn_timeouts = 0;
        after_turn.last_turn_timed_out = false;
    } else if (plan.role == .verifier) {
        after_turn.consecutive_verifier_timeouts = 0;
    }
    const wrapup_claimed_unverified_completion = plan.is_budget_wrapup and
        plan.role == .worker and
        after_turn.status == .complete and
        !after_turn.verify_enabled;
    if (plan.is_budget_wrapup and plan.role == .worker and after_turn.status != .verifying and
        !(after_turn.status == .complete and after_turn.verify_enabled))
    {
        after_turn.status = .budget_limited;
    }
    const verifier_exited_without_verdict = plan.role == .verifier and
        after_turn.status == .verifying and
        result.exit_code != 0 and
        !result.was_interrupted;
    applyScheduledWorkerEtiquette(
        &after_turn,
        plan.role,
        work.session_active,
        work.session_prior,
        plan.is_budget_wrapup,
    );
    const failed = result.exit_code != 0 or interrupted or retry.exhausted;
    if (failed and !verifier_exited_without_verdict) {
        return try recordTurnFailure(work, &after_turn, result, &retry, elapsed_ms);
    }
    try recordTurnSuccess(work, &after_turn, result, elapsed_ms);
    if (shouldCompact(work, after_turn, result)) {
        try runCompactionHandoff(work, &after_turn, result);
    }
    if (plan.is_budget_wrapup and after_turn.status == .budget_limited) {
        const reason: BudgetFinish = if (wrapup_claimed_unverified_completion)
            .unverified_completion
        else
            .wrapup_recorded;
        return try finishBudgetLimited(services, work.presenter, &after_turn, reason);
    }
    return try handleVerifierDisposition(work, &after_turn, verifier_unconfirmed_attempts);
}

fn shouldCompact(
    work: *const TurnWork,
    state: store_mod.LoopState,
    result: *const backend.TurnExecutionResult,
) bool {
    const threshold = state.compact_threshold_pct orelse return false;
    const window = work.resolved_context_window orelse return false;
    if (state.context_mode != .@"continue" or work.plan.role != .worker or
        work.plan.is_budget_wrapup or state.status != .active or state.worker_session_id == null)
        return false;
    std.debug.assert(threshold > 0 and threshold <= 100);
    std.debug.assert(window.tokens > 0);
    return compactionThresholdReached(result.last_input_tokens, window.tokens, threshold);
}

pub fn compactionThresholdReached(
    last_input_tokens: u64,
    window_tokens: u64,
    threshold_pct: u8,
) bool {
    std.debug.assert(window_tokens > 0);
    std.debug.assert(threshold_pct > 0 and threshold_pct <= 100);
    const scaled_input = @as(u128, last_input_tokens) * @as(u128, 100);
    const scaled_window = @as(u128, window_tokens) * @as(u128, threshold_pct);
    std.debug.assert(scaled_input / 100 == @as(u128, last_input_tokens));
    return scaled_input >= scaled_window;
}

fn runCompactionHandoff(
    work: *const TurnWork,
    state: *store_mod.LoopState,
    worker_result: *const backend.TurnExecutionResult,
) !void {
    const services = work.services;
    const allocator = services.allocator;
    const window = work.resolved_context_window orelse return;
    const threshold = state.compact_threshold_pct orelse return;
    const session_id = state.worker_session_id orelse return;
    std.debug.assert(work.plan.role == .worker);
    std.debug.assert(state.context_mode == .@"continue");
    std.debug.assert(state.status == .active);
    std.debug.assert(session_id.len > 0);
    const handoff_plan: TurnPlan = .{
        .role = .handoff,
        .turn_number = state.turns_completed,
        .execution = roleSettings(state.*, .handoff),
        .turn_backend = state.backend,
        .session_id = session_id,
        .prompt_kind = .handoff,
        .is_budget_wrapup = false,
    };
    std.debug.assert(handoff_plan.turn_number > 0);
    const context = promptContext(services, state.*, handoff_plan.turn_number, null);
    const prompt = try prompts.renderPrompt(allocator, .handoff, context);
    defer allocator.free(prompt);
    var handoff_work = work.*;
    handoff_work.current = state.*;
    handoff_work.plan = handoff_plan;
    handoff_work.session_active = state.etiquette_active;
    handoff_work.session_prior = state.etiquette_submissions;
    handoff_work.previous_status = state.status;
    const execution = try executeTurnWork(&handoff_work, prompt);
    var handoff_result: ?backend.TurnExecutionResult = null;
    var elapsed_ms: u64 = 0;
    switch (execution) {
        .finished => {},
        .retry => |retry| {
            elapsed_ms = retry.elapsed_ms;
            handoff_result = retry.run.result;
            if (handoff_result == null) {
                std.debug.assert(retry.run.interrupted or retry.run.exhausted);
            }
        },
    }
    defer if (handoff_result) |*result| result.deinit();
    const result = if (handoff_result) |*value| value else null;
    const succeeded = if (result) |value|
        !value.timed_out and value.exit_code == 0 and !value.was_interrupted
    else
        false;
    const candidate_text = if (result) |value| value.last_assistant_text else null;
    const has_handoff_text = succeeded and candidate_text != null and
        std.mem.trim(u8, candidate_text.?, " \t\r\n").len > 0;
    const assistant_text = if (has_handoff_text)
        candidate_text.?
    else if (worker_result.last_assistant_text) |text|
        text
    else
        "Handoff unavailable; inspect the latest turn summary and current worktree.";
    const pending = try allocator.dupe(u8, assistant_text);
    errdefer allocator.free(pending);
    state.pending_handoff = pending;
    state.worker_session_id = null;
    state.last_turn_input_tokens = 0;
    state.etiquette_submissions = 0;
    state.updated_at_ms = nowMilliseconds(services);
    if (result) |value| {
        state.tokens_used +|= value.tokens_used;
        try services.store.appendTurnLog(allocator, work.id, .{
            .turn = state.turns_completed,
            .role = .handoff,
            .backend = state.backend,
            .session_id = session_id,
            .tokens_delta = value.tokens_used,
            .duration_ms = elapsed_ms,
            .outcome = if (value.timed_out)
                .timed_out
            else if (succeeded)
                .continued
            else
                .@"error",
            .summary = assistant_text,
        });
    } else {
        try services.store.appendTurnLog(allocator, work.id, .{
            .turn = state.turns_completed,
            .role = .handoff,
            .backend = state.backend,
            .session_id = session_id,
            .duration_ms = elapsed_ms,
            .outcome = .@"error",
            .summary = assistant_text,
        });
    }
    try services.store.saveState(allocator, state.*);
    if (result) |value| {
        if (value.timed_out) {
            try work.presenter.turnTimedOut(
                allocator,
                state.turn_timeout_seconds orelse 1,
                false,
            );
        }
        try work.presenter.turnCompleted(
            allocator,
            state.status,
            value.tokens_used,
            elapsed_ms,
        );
    }
    try work.presenter.compactionRotated(
        allocator,
        worker_result.last_input_tokens,
        window.tokens,
        threshold,
        !has_handoff_text,
    );
    allocator.free(pending);
    state.pending_handoff = null;
}

fn logTurnCompletion(
    services: Services,
    work: *const TurnWork,
    log_context: loop_log.Pair.Context,
    result: *const backend.TurnExecutionResult,
    tokens_total: u64,
    status: store_mod.LoopStatus,
) !void {
    std.debug.assert(work.id.len > 0);
    std.debug.assert(tokens_total >= result.tokens_used);
    std.debug.assert(log_context.turn != null);
    if (work.log_pair.*) |*pair| {
        if (result.session_id) |session| {
            try pair.recordContext(
                services.allocator,
                services.io,
                work.id,
                log_context,
                "session",
                session,
            );
        }
        const totals = try std.fmt.allocPrint(
            services.allocator,
            "turn={d} total={d}",
            .{ result.tokens_used, tokens_total },
        );
        defer services.allocator.free(totals);
        try pair.recordContext(
            services.allocator,
            services.io,
            work.id,
            log_context,
            "tokens",
            totals,
        );
        try pair.recordContext(
            services.allocator,
            services.io,
            work.id,
            log_context,
            "turn_end",
            @tagName(status),
        );
        try pair.sync(services.io, .turn_sync);
    }
}

fn recordTurnFailure(
    work: *const TurnWork,
    after_turn: *store_mod.LoopState,
    result: *const backend.TurnExecutionResult,
    retry: *const RetryRun,
    elapsed_ms: u64,
) !?ExitCode {
    const services = work.services;
    const plan = work.plan;
    std.debug.assert(plan.turn_number > 0);
    const interrupted = retry.interrupted or result.was_interrupted;
    const summary = if (interrupted)
        "Loop paused by SIGINT or SIGTERM."
    else if (after_turn.status == .blocked)
        after_turn.last_blocker_summary orelse "Loop reached the blocker limit."
    else if (result.stderr_tail.len > 0)
        result.stderr_tail
    else
        "backend exited unsuccessfully";
    if (interrupted or retry.exhausted) after_turn.status = .paused;
    try services.store.appendTurnLog(services.allocator, work.id, .{
        .turn = plan.turn_number,
        .role = plan.role,
        .backend = plan.turn_backend,
        .session_id = loggedSessionId(&plan, after_turn, result),
        .tokens_delta = result.tokens_used,
        .duration_ms = elapsed_ms,
        .outcome = .@"error",
        .summary = summary,
    });
    try services.store.saveState(services.allocator, after_turn.*);
    if (after_turn.status != work.previous_status) {
        if (work.log_pair.*) |*pair| {
            try pair.recordContext(
                services.allocator,
                services.io,
                work.id,
                turnLogContext(plan),
                "status",
                @tagName(after_turn.status),
            );
        }
        try work.presenter.statusChanged(
            services.allocator,
            work.previous_status,
            after_turn.status,
        );
    }
    try work.presenter.turnCompleted(
        services.allocator,
        after_turn.status,
        result.tokens_used,
        elapsed_ms,
    );
    if (interrupted or retry.exhausted) {
        return try pauseLoop(services, work.presenter, work.id, summary);
    }
    if (plan.is_budget_wrapup and plan.role == .worker and after_turn.status != .blocked) {
        return try finishBudgetLimited(services, work.presenter, after_turn, .wrapup_failed);
    }
    try finishLoop(
        services,
        work.presenter,
        after_turn.status,
        after_turn.turns_completed,
        after_turn.tokens_used,
        summary,
    );
    return .failure;
}

fn recordTurnTimeout(
    work: *const TurnWork,
    after_turn: *store_mod.LoopState,
    result: *const backend.TurnExecutionResult,
    elapsed_ms: u64,
) !?ExitCode {
    const services = work.services;
    const plan = work.plan;
    std.debug.assert(result.timed_out);
    std.debug.assert(plan.turn_number > 0);
    std.debug.assert(after_turn.turns_completed >= work.current.turns_completed);
    const timeout_seconds = work.current.turn_timeout_seconds;
    const summary = if (timeout_seconds) |seconds|
        try std.fmt.allocPrint(services.allocator, "Turn timed out after {d}s.", .{seconds})
    else
        try services.allocator.dupe(u8, "Turn timed out.");
    defer services.allocator.free(summary);
    if (work.log_pair.*) |*pair| {
        try pair.recordContext(
            services.allocator,
            services.io,
            work.id,
            turnLogContext(plan),
            "timeout",
            summary,
        );
        try pair.sync(services.io, .turn_sync);
    }
    try services.store.appendTurnLog(services.allocator, work.id, .{
        .turn = plan.turn_number,
        .role = plan.role,
        .backend = plan.turn_backend,
        .session_id = loggedSessionId(&plan, after_turn, result),
        .tokens_delta = result.tokens_used,
        .duration_ms = elapsed_ms,
        .outcome = .timed_out,
        .summary = summary,
    });
    if (plan.role == .worker) {
        after_turn.consecutive_turn_timeouts +|= 1;
        after_turn.consecutive_verifier_timeouts = 0;
        after_turn.last_turn_timed_out = true;
        if (after_turn.worker_session_id == null) {
            after_turn.worker_context_restart_pending = true;
        }
    } else if (plan.role == .verifier) {
        std.debug.assert(work.current.status == .verifying);
        after_turn.status = .verifying;
        after_turn.last_verifier_feedback = work.current.last_verifier_feedback;
        after_turn.blocked_strikes = work.current.blocked_strikes;
        after_turn.consecutive_verifier_timeouts +|= 1;
    }
    after_turn.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(services.allocator, after_turn.*);
    if (timeout_seconds) |seconds| {
        const pauses = if (plan.role == .worker)
            after_turn.consecutive_turn_timeouts >= 2
        else if (plan.role == .verifier)
            after_turn.consecutive_verifier_timeouts >= 2
        else
            false;
        try work.presenter.turnTimedOut(services.allocator, seconds, pauses);
    }
    try work.presenter.turnCompleted(
        services.allocator,
        after_turn.status,
        result.tokens_used,
        elapsed_ms,
    );
    if (plan.is_budget_wrapup and plan.role == .worker) {
        return try finishBudgetLimited(services, work.presenter, after_turn, .wrapup_failed);
    }
    if (plan.role == .verifier and after_turn.consecutive_verifier_timeouts < 2) return null;
    if (plan.role == .worker and after_turn.consecutive_turn_timeouts < 2) return null;
    const reason = if (timeout_seconds) |seconds|
        try std.fmt.allocPrint(
            services.allocator,
            "Loop {s} paused after 2 consecutive {s} turn timeouts of {d}s each. " ++
                "Raise --turn-timeout or reduce the work per turn.",
            .{ work.id, @tagName(plan.role), seconds },
        )
    else
        try std.fmt.allocPrint(
            services.allocator,
            "Loop {s} paused after 2 consecutive {s} turn timeouts. " ++
                "Raise --turn-timeout or reduce the work per turn.",
            .{ work.id, @tagName(plan.role) },
        );
    defer services.allocator.free(reason);
    return try pauseLoop(services, work.presenter, work.id, reason);
}

fn recordTurnSuccess(
    work: *const TurnWork,
    after_turn: *store_mod.LoopState,
    result: *const backend.TurnExecutionResult,
    elapsed_ms: u64,
) !void {
    const services = work.services;
    const plan = work.plan;
    std.debug.assert(work.id.len > 0);
    std.debug.assert(plan.turn_number > 0);
    std.debug.assert(result.tokens_used <= after_turn.tokens_used);
    const blocked_again = plan.role == .worker and
        after_turn.blocked_strikes > work.blocked_strikes_before;
    const outcome = if (blocked_again)
        store_mod.TurnOutcome.blocked
    else
        turnOutcome(plan.role, after_turn.status);
    try services.store.appendTurnLog(services.allocator, work.id, .{
        .turn = plan.turn_number,
        .role = plan.role,
        .backend = plan.turn_backend,
        .session_id = loggedSessionId(&plan, after_turn, result),
        .tokens_delta = result.tokens_used,
        .duration_ms = elapsed_ms,
        .outcome = outcome,
        .summary = result.last_assistant_text orelse "",
    });
    const clears_feedback = plan.prompt_kind == .continuation or plan.prompt_kind == .fresh;
    if (plan.role == .worker and clears_feedback) after_turn.last_verifier_feedback = null;
    if (plan.role == .worker) {
        if (after_turn.pending_handoff != null) after_turn.pending_handoff = null;
        after_turn.worker_context_restart_pending = false;
    }
    try services.store.saveState(services.allocator, after_turn.*);
    if (after_turn.status != work.previous_status) {
        if (work.log_pair.*) |*pair| {
            try pair.recordContext(
                services.allocator,
                services.io,
                work.id,
                turnLogContext(plan),
                "status",
                @tagName(after_turn.status),
            );
        }
        try work.presenter.statusChanged(
            services.allocator,
            work.previous_status,
            after_turn.status,
        );
    }
    try work.presenter.turnCompleted(
        services.allocator,
        after_turn.status,
        result.tokens_used,
        elapsed_ms,
    );
}

fn handleVerifierDisposition(
    work: *const TurnWork,
    after_turn: *const store_mod.LoopState,
    verifier_unconfirmed_attempts: *u8,
) !?ExitCode {
    const services = work.services;
    std.debug.assert(work.plan.turn_number > 0);
    std.debug.assert(work.id.len > 0);
    std.debug.assert(after_turn.turns_completed >= work.current.turns_completed);
    if (work.plan.role == .verifier) {
        if (after_turn.status == .complete) return null;
        if (after_turn.status == .active) {
            verifier_unconfirmed_attempts.* = 0;
            return null;
        }
        if (after_turn.status == .verifying) {
            verifier_unconfirmed_attempts.* += 1;
            if (verifier_unconfirmed_attempts.* < 2) return null;
            var retry_state_parsed = try services.store.loadState(services.allocator, work.id);
            defer retry_state_parsed.deinit();
            var retry_state = retry_state_parsed.value;
            retry_state.status = .active;
            retry_state.blocked_strikes = 0;
            retry_state.last_verifier_feedback =
                "Verifier exited without calling 'matcha loop verify'. Retry the " ++
                "verifier or address its findings, then report completion again.";
            retry_state.updated_at_ms = nowMilliseconds(services);
            try services.store.saveState(services.allocator, retry_state);
            try work.presenter.statusChanged(services.allocator, .verifying, .active);
            verifier_unconfirmed_attempts.* = 0;
        }
    } else if (after_turn.status == .verifying) {
        verifier_unconfirmed_attempts.* = 0;
    }
    return null;
}

const RetryRun = struct {
    result: ?backend.TurnExecutionResult = null,
    exhausted: bool = false,
    interrupted: bool = false,
};

fn runWithRetries(
    services: Services,
    request: backend.TurnRequest,
    log_pair: ?*loop_log.Pair,
    log_context: loop_log.Pair.Context,
    allow_retries: bool,
) !RetryRun {
    const delays_ms = [_]u64{ 5000, 15000, 45000 };
    std.debug.assert(request.argv.len > 0);
    std.debug.assert(delays_ms.len == 3);
    std.debug.assert(log_context.role == null or log_context.role.?.len > 0);
    var retry_index: usize = 0;
    while (true) {
        std.debug.assert(retry_index <= delays_ms.len);
        if (signalWasCaught()) return .{ .interrupted = true };
        const attempt: u32 = @intCast(retry_index + 1);
        if (log_pair) |pair| {
            var attempt_context = log_context;
            attempt_context.attempt = attempt;
            try pair.recordContext(
                services.allocator,
                services.io,
                request.loop_id,
                attempt_context,
                "attempt_start",
                "backend attempt started",
            );
        }
        var attempt_request = request;
        attempt_request.log_context = log_context;
        attempt_request.log_context.attempt = @intCast(retry_index + 1);
        var result = try services.runner.runTurn(attempt_request);
        var result_owned = true;
        errdefer if (result_owned) result.deinit();
        if (log_pair) |pair| {
            var attempt_context = log_context;
            attempt_context.attempt = attempt;
            const payload = if (result.exit_code == 0) "success" else "failure";
            try pair.recordContext(
                services.allocator,
                services.io,
                request.loop_id,
                attempt_context,
                "attempt_end",
                payload,
            );
        }
        if (result.exit_code == 0 and !result.was_interrupted) return .{ .result = result };
        if (result.was_interrupted or signalWasCaught()) {
            return .{ .result = result, .interrupted = true };
        }
        if (result.timed_out) return .{ .result = result };
        if (!allow_retries) return .{ .result = result };
        if (retry_index == delays_ms.len) return .{ .result = result, .exhausted = true };

        result.deinit();
        result_owned = false;
        const delay_ms = delays_ms[retry_index];
        retry_index += 1;
        retryDelay(services, delay_ms) catch |err| {
            if (signalWasCaught()) return .{ .interrupted = true };
            return err;
        };
        if (signalWasCaught()) return .{ .interrupted = true };
    }
}

fn retryDelay(services: Services, delay_ms: u64) !void {
    if (services.sleeper) |sleeper| {
        try sleeper.sleep(services.io, delay_ms);
        return;
    }
    var remaining_ms = delay_ms;
    while (remaining_ms > 0 and !signalWasCaught()) {
        const slice_ms = @min(remaining_ms, 100);
        std.debug.assert(slice_ms <= remaining_ms);
        std.debug.assert(slice_ms <= 100);
        std.debug.assert(slice_ms > 0);
        const duration: std.Io.Clock.Duration = .{
            .raw = .{ .nanoseconds = @as(i96, @intCast(slice_ms)) * std.time.ns_per_ms },
            .clock = .awake,
        };
        try duration.sleep(services.io);
        remaining_ms -= slice_ms;
    }
}

fn pauseLoop(
    services: Services,
    presenter: *stream.Presenter,
    id: []const u8,
    reason: []const u8,
) !ExitCode {
    std.debug.assert(id.len > 0);
    std.debug.assert(reason.len > 0);
    var parsed = try services.store.loadState(services.allocator, id);
    defer parsed.deinit();
    var state = parsed.value;
    std.debug.assert(state.id.len > 0);
    if (state.status == .complete) {
        const outcome = state.completion_summary orelse "Loop completed.";
        try finishLoop(
            services,
            presenter,
            state.status,
            state.turns_completed,
            state.tokens_used,
            outcome,
        );
        return .ok;
    }
    const previous = state.status;
    state.status = .paused;
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(services.allocator, state);
    if (previous != .paused) {
        try presenter.statusChanged(services.allocator, previous, .paused);
    }

    const resume_hint = try std.fmt.allocPrint(
        services.allocator,
        "Resume: matcha loop resume {s}",
        .{id},
    );
    defer services.allocator.free(resume_hint);
    try services.stdout.writeAll(reason);
    try services.stdout.writeByte('\n');
    try services.stdout.print("{s}\n", .{resume_hint});
    var outcome = std.Io.Writer.Allocating.init(services.allocator);
    defer outcome.deinit();
    try outcome.writer.print("{s}. {s}", .{ reason, resume_hint });
    if (state.worker_session_id) |session_id| {
        const native = try backend.formatNativeResumeCommand(
            services.allocator,
            state.backend,
            state.backend_bin,
            session_id,
        );
        defer services.allocator.free(native);
        try services.stdout.print("Attach: {s}\n", .{native});
        try outcome.writer.print(". Attach: {s}", .{native});
    }
    try services.stdout.flush();
    try finishLoop(
        services,
        presenter,
        .paused,
        state.turns_completed,
        state.tokens_used,
        outcome.written(),
    );
    return .failure;
}

fn finishLoop(
    services: Services,
    presenter: *stream.Presenter,
    status: store_mod.LoopStatus,
    turns: u32,
    tokens: u64,
    outcome: []const u8,
) !void {
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(outcome.len > 0);
    var state = try services.store.loadState(services.allocator, presenter.loop_id);
    defer state.deinit();
    const history = services.store.readRecentTurnLog(
        services.allocator,
        presenter.loop_id,
        100,
    ) catch try services.allocator.dupe(u8, "");
    defer services.allocator.free(history);
    const summary = try loop_summary.render(services.allocator, state.value, history);
    defer services.allocator.free(summary);
    presenter.final_summary = summary;
    defer presenter.final_summary = null;
    try presenter.loopFinished(services.allocator, status, turns, tokens, outcome);
}

fn nowMilliseconds(services: Services) u64 {
    if (services.clock) |clock| return clock.nowMilliseconds();
    return @intCast(@max(0, std.Io.Clock.real.now(services.io).toMilliseconds()));
}

fn reachedBudget(services: Services, state: store_mod.LoopState) ?BudgetReason {
    if (state.max_turns) |limit| if (state.turns_completed >= limit) return .max_turns;
    if (state.token_budget) |limit| if (state.tokens_used >= limit) return .token_budget;
    if (state.timeout_seconds) |limit| {
        const elapsed_ms = nowMilliseconds(services) -| state.started_at_ms;
        if (elapsed_ms / 1000 >= limit) return .timeout;
    }
    return null;
}

const EtiquetteSnapshot = struct {
    active: bool,
    initialized: bool,
    interval: u32,
    submissions: u32,
};

fn persistEtiquetteSnapshot(services: Services, id: []const u8, snapshot: EtiquetteSnapshot) !void {
    std.debug.assert(id.len > 0);
    std.debug.assert(snapshot.interval > 0);
    var parsed = try services.store.loadState(services.allocator, id);
    defer parsed.deinit();
    var state = parsed.value;
    state.etiquette_active = snapshot.active;
    state.etiquette_initialized = snapshot.initialized;
    state.etiquette_interval = snapshot.interval;
    state.etiquette_submissions = snapshot.submissions;
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(services.allocator, state);
}

fn promptContext(
    services: Services,
    state: store_mod.LoopState,
    turn_number: u32,
    etiquette_text: ?[]const u8,
) prompts.PromptContext {
    std.debug.assert(turn_number > 0);
    std.debug.assert(state.id.len > 0);
    const current_ms = nowMilliseconds(services);
    return .{
        .objective = state.objective,
        .loop_id = state.id,
        .turn_number = turn_number,
        .tokens_used = state.tokens_used,
        .token_budget = state.token_budget,
        .max_turns = state.max_turns,
        .elapsed_seconds = (current_ms -| state.started_at_ms) / 1000,
        .timeout_seconds = state.timeout_seconds,
        .turn_timeout_seconds = state.turn_timeout_seconds,
        .blocked_strikes = state.blocked_strikes,
        .last_blocker_summary = state.last_blocker_summary,
        .last_verifier_feedback = state.last_verifier_feedback,
        .pending_handoff = state.pending_handoff,
        .worker_completion_summary = state.completion_summary,
        .etiquette = etiquette_text,
        .last_turn_timed_out = state.last_turn_timed_out,
    };
}

const BudgetReason = enum { max_turns, token_budget, timeout };
const BudgetFinish = enum { wrapup_recorded, wrapup_failed, unverified_completion };

fn finishBudgetLimited(
    services: Services,
    presenter: *stream.Presenter,
    state: *store_mod.LoopState,
    reason: BudgetFinish,
) !ExitCode {
    const previous = state.status;
    state.status = .budget_limited;
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(state.id.len > 0);
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(services.allocator, state.*);
    if (previous != state.status) {
        try presenter.statusChanged(services.allocator, previous, state.status);
    }
    const outcome = switch (reason) {
        .wrapup_recorded => "Budget reached; wrap-up recorded.",
        .wrapup_failed => "Budget reached; wrap-up turn failed.",
        .unverified_completion => "Budget reached; completion was not independently verified.",
    };
    const elapsed_seconds = (nowMilliseconds(services) -| state.started_at_ms) / 1000;
    const summary = try std.fmt.allocPrint(
        services.allocator,
        "{s} Turns: {d}. Tokens: {d}. Elapsed: {d}s. " ++
            "Resume with: matcha loop resume {s}",
        .{
            outcome,
            state.turns_completed,
            state.tokens_used,
            elapsed_seconds,
            state.id,
        },
    );
    defer services.allocator.free(summary);
    try finishLoop(
        services,
        presenter,
        state.status,
        state.turns_completed,
        state.tokens_used,
        summary,
    );
    return .failure;
}

fn turnOutcome(role: store_mod.TurnRole, status: store_mod.LoopStatus) store_mod.TurnOutcome {
    if (role == .verifier) {
        return if (status == .complete)
            .verifier_pass
        else if (status == .active)
            .verifier_fail
        else
            .@"error";
    }
    return switch (status) {
        .active => .continued,
        .verifying, .complete => .complete,
        .blocked => .blocked,
        .paused, .budget_limited => .@"error",
    };
}

fn applyScheduledWorkerEtiquette(
    state: *store_mod.LoopState,
    role: store_mod.TurnRole,
    session_active: bool,
    session_prior: u32,
    is_budget_wrapup: bool,
) void {
    if (role != .worker or !session_active or is_budget_wrapup) return;
    state.etiquette_submissions = session_prior +| 1;
    state.etiquette_initialized = true;
    std.debug.assert(state.etiquette_submissions >= session_prior);
    std.debug.assert(state.etiquette_initialized);
}

const PersistSessionContext = struct {
    allocator: std.mem.Allocator,
    store: *store_mod.Store,
    loop_id: []const u8,

    fn persist(context: ?*anyopaque, session_id: []const u8) anyerror!void {
        std.debug.assert(context != null);
        const self: *PersistSessionContext = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.loop_id.len > 0);
        var parsed = try self.store.loadState(self.allocator, self.loop_id);
        defer parsed.deinit();
        var state = parsed.value;
        std.debug.assert(state.id.len > 0);
        state.worker_session_id = session_id;
        const now_ms = std.Io.Clock.real.now(self.store.io).toMilliseconds();
        state.updated_at_ms = @intCast(@max(0, now_ms));
        try self.store.saveState(self.allocator, state);
    }
};
