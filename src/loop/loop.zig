const std = @import("std");
pub const backend = @import("loop_backend.zig");
pub const etiquette = @import("../etiquette/etiquette.zig");
const loop_config = @import("loop_config.zig");
pub const options = @import("loop_options.zig");
pub const loop_log = @import("loop_log.zig");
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
    if (pid > 0) _ = kill(pid, @intCast(@backingInt(signal)));
}

pub const SignalGuard = struct {
    old_interrupt: std.posix.Sigaction,
    old_terminate: std.posix.Sigaction,

    fn install() SignalGuard {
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
        return .{ .old_interrupt = old_interrupt, .old_terminate = old_terminate };
    }

    fn deinit(self: *SignalGuard) void {
        active_child_pid.store(-1, .release);
        std.posix.sigaction(std.posix.SIG.INT, &self.old_interrupt, null);
        std.posix.sigaction(std.posix.SIG.TERM, &self.old_terminate, null);
    }
};

fn childIdChanged(_: ?*anyopaque, child_id: ?std.process.Child.Id) void {
    if (child_id) |pid| active_child_pid.store(@intCast(pid), .release) else active_child_pid.store(-1, .release);
}

pub fn signalWasCaught() bool {
    return caught_signal.load(.acquire) != 0;
}

pub fn run(services: Services, run_options: options.RunOptions) !ExitCode {
    const allocator = services.allocator;
    const cwd = try std.process.currentPathAlloc(services.io, allocator);
    defer allocator.free(cwd);
    const id = try services.store.generateLoopId();
    defer allocator.free(id);
    const now = nowMilliseconds(services);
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
        .extra_args = run_options.extra_backend_args,
        .etiquette_interval = run_options.etiquette_reminder_every,
    };
    preflightRoles(services, state) catch return .failure;
    try services.store.createLoop(state);

    return runExisting(services, run_options, id, false);
}

pub fn resumeLoop(services: Services, id: []const u8, objective: ?[]const u8) !ExitCode {
    return resumeLoopWithOptions(services, id, .{ .objective = objective });
}

pub fn resumeLoopWithPolicy(services: Services, id: []const u8, objective: ?[]const u8, sandbox: ?options.SandboxPolicy, yolo: bool) !ExitCode {
    return resumeLoopWithOptions(services, id, .{ .objective = objective, .sandbox = sandbox, .yolo = yolo });
}

pub fn resumeLoopWithOptions(services: Services, id: []const u8, patch: options.ResumeOptions) !ExitCode {
    const allocator = services.allocator;
    var loaded = try services.store.loadState(id);
    defer loaded.deinit();
    var state = loaded.value;
    if (state.status == .complete or state.status == .blocked) return error.LoopCannotResume;
    if (patch.sandbox != null and patch.yolo) {
        if (services.stderr) |writer| try writer.writeAll("Sandbox and yolo cannot be selected together.\n");
        return .failure;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(services.io, a);
    if (!state.verify_enabled and (patch.verifier_bin_explicit or patch.verifier_model_explicit or patch.verifier_reasoning_explicit)) return invalidResume(services, "verifier override", error.VerificationDisabled);
    for ([_]?[]const u8{ patch.model, patch.verifier_model }) |maybe_model| {
        if (maybe_model) |model| {
            if (std.mem.indexOfScalar(u8, model, 0) != null) return invalidResume(services, "model", error.InvalidModel);
        }
    }
    if (try applyResumePatch(services, &state, patch, a, cwd)) |code| return code;
    if (!std.mem.eql(u8, cwd, state.cwd)) {
        if (services.stderr) |stderr| {
            try stderr.print("Warning: resuming loop {s} from {s}; backend will restore saved working directory {s}.\n", .{ id, cwd, state.cwd });
            try stderr.flush();
        }
    }
    preflightRoles(services, state) catch return .failure;
    if (state.log_dir) |directory| loop_log.validateDestination(a, services.io, directory) catch |err| return invalidResume(services, "--log-dir", err);
    state.status = .active;
    state.last_audit_failure = null;
    if (state.schema_version < 2) state.schema_version = 2;
    if (patch.objective) |new_objective| {
        state.objective = new_objective;
        state.blocked_strikes = 0;
        state.objective_update_pending = true;
    }
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(state);
    const run_options = runOptionsFromState(state);
    return runExisting(services, run_options, id, true);
}

fn applyResumePatch(
    services: Services,
    state: *store_mod.LoopState,
    patch: options.ResumeOptions,
    a: std.mem.Allocator,
    cwd: []const u8,
) !?ExitCode {
    if (patch.backend_bin) |value| state.backend_bin = loop_config.resolveExecutablePath(a, services.io, cwd, value) catch |err| return try invalidResume(services, "--backend-bin", err);
    if (patch.verifier_bin_explicit) {
        state.verifier_options.backend_bin = if (patch.verifier_bin) |value| loop_config.resolveExecutablePath(a, services.io, cwd, value) catch |err| return try invalidResume(services, "--verifier-bin", err) else null;
        state.verifier_options.backend_bin_explicit = true;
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
    for (patch.env_files) |file| {
        const resolved = try std.fs.path.resolve(a, &.{ cwd, file });
        loop_config.applyEnvFile(a, services.io, &state.env, resolved, services.stderr orelse services.stdout) catch return .failure;
    }
    for (patch.env) |entry| loop_config.mergeEnv(a, &state.env, entry) catch |err| return try invalidResume(services, "--env", err);
    if (patch.path_prepend_explicit) state.path_prepend = loop_config.resolvePaths(a, services.io, cwd, patch.path_prepend) catch |err| return try invalidResume(services, "--path-prepend", err);
    if (patch.log_dir) |value| state.log_dir = std.fs.path.resolve(a, &.{ cwd, value }) catch |err| return try invalidResume(services, "--log-dir", err);
    if (patch.sandbox != null or patch.yolo) state.policy_validation_enabled = true;
    if (patch.sandbox) |policy| {
        state.sandbox = policy;
        state.yolo = false;
    } else if (patch.yolo) {
        state.sandbox = null;
        state.yolo = true;
    }
    return null;
}

fn invalidResume(services: Services, flag: []const u8, err: anyerror) !ExitCode {
    if (services.stderr) |writer| {
        try writer.print("Invalid resume setting {s}: {s}\n", .{ flag, @errorName(err) });
        try writer.flush();
    }
    return .failure;
}

pub fn runOptionsFromState(state: store_mod.LoopState) options.RunOptions {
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
        .output_mode = state.output_mode,
        .log_dir = state.log_dir,
        .prompt = state.objective,
        .extra_backend_args = state.extra_args,
        .etiquette_reminder_every = state.etiquette_interval,
    };
}

pub fn roleSettings(state: store_mod.LoopState, role: store_mod.TurnRole) backend.BackendOptions {
    const selected = if (role == .verifier) state.verifier_backend orelse state.backend else state.backend;
    const same_backend = selected == state.backend;
    const worker: backend.BackendOptions = .{ .backend = selected, .backend_bin = if (same_backend) state.backend_bin else null, .model = state.model, .reasoning_effort = state.reasoning_effort, .yolo = state.yolo, .sandbox = state.sandbox, .legacy_policy_passthrough = !state.policy_validation_enabled, .extra_args = state.extra_args };
    if (role == .worker) return worker;
    const verifier = state.verifier_options;
    return .{
        .backend = selected,
        .backend_bin = if (verifier.backend_bin_explicit) verifier.backend_bin else if (same_backend) state.backend_bin else null,
        .model = if (verifier.model_explicit) verifier.model else if (same_backend or !state.separate_verifier_settings) state.model else null,
        .reasoning_effort = if (verifier.reasoning_explicit) verifier.reasoning_effort else if (same_backend) state.reasoning_effort else null,
        .yolo = state.yolo,
        .sandbox = state.sandbox,
        .legacy_policy_passthrough = !state.policy_validation_enabled,
        .extra_args = if (verifier.args_explicit or state.separate_verifier_settings) verifier.args else state.extra_args,
    };
}

fn preflightRoles(services: Services, state: store_mod.LoopState) !void {
    for ([_]store_mod.TurnRole{ .worker, .verifier }) |role| {
        if (role == .verifier and !state.verify_enabled) continue;
        backend.validatePolicy(roleSettings(state, role), services.stderr) catch |err| {
            if (services.stderr) |writer| try writer.print("Cannot start {s}: {s}\n", .{ @tagName(role), @errorName(err) });
            return err;
        };
    }
    var environment = try backend.buildChildEnvironmentConfigured(services.allocator, services.io, services.parent_environment, state.id, state.env, state.path_prepend);
    defer environment.deinit();
    for ([_]store_mod.TurnRole{ .worker, .verifier }) |role| {
        if (role == .verifier and !state.verify_enabled) continue;
        services.runner.preflight(.{
            .allocator = services.allocator,
            .io = services.io,
            .config = roleSettings(state, role),
            .environ_map = &environment.map,
            .cwd = state.cwd,
            .diagnostics = services.stderr,
        }) catch |err| {
            if (services.stderr) |writer| try writer.print("Cannot start {s}: {s}\n", .{ @tagName(role), @errorName(err) });
            return err;
        };
    }
}

pub fn runExisting(services: Services, run_options: options.RunOptions, id: []const u8, is_resume: bool) !ExitCode {
    const allocator = services.allocator;
    var open_failure: ?loop_log.OpenFailure = null;
    defer if (open_failure) |failure| failure.deinit(allocator);
    var log_pair: ?loop_log.Pair = if (run_options.log_dir) |directory|
        loop_log.openWithReport(allocator, services.io, directory, id, services.log_fault, &open_failure) catch |err| {
            if (open_failure) |failure| return auditStop(services, id, failure.path, failure.operation, failure.cause);
            return auditStop(services, id, directory, "open log pair", err);
        }
    else
        null;
    defer if (log_pair) |*pair| pair.deinit(services.io);
    if (log_pair) |*pair| {
        var snapshot = try services.store.loadState(id);
        defer snapshot.deinit();
        snapshot.value.last_invocation_id = pair.invocation_id;
        try services.store.saveState(snapshot.value);
        pair.record(services.io, id, if (is_resume) "resume" else "start", "invocation started") catch |err| return auditStopPair(services, id, run_options.log_dir.?, pair, err);
        if (services.stderr) |stderr| {
            try stderr.print("Loop logs: {s}/{s}.log and {s}/{s}.jsonl\n", .{ run_options.log_dir.?, pair.invocation_id, run_options.log_dir.?, pair.invocation_id });
            try stderr.flush();
        }
    }
    const exit_code = runExistingBody(services, run_options, id, &log_pair) catch |err| {
        if (log_pair) |*pair| {
            if (pair.failure != null) return auditStopPair(services, id, run_options.log_dir.?, pair, err);
        }
        return err;
    };
    if (log_pair) |*pair| {
        var final_state = try services.store.loadState(id);
        defer final_state.deinit();
        pair.record(services.io, id, "final", @tagName(final_state.value.status)) catch |err| return auditStopPair(services, id, run_options.log_dir.?, pair, err);
        pair.sync(services.io, .final_sync) catch |err| return auditStopPair(services, id, run_options.log_dir.?, pair, err);
    }
    return exit_code;
}

fn auditStopPair(services: Services, id: []const u8, directory: []const u8, pair: *loop_log.Pair, err: anyerror) !ExitCode {
    if (pair.failure) |failure| {
        const path = try std.fmt.allocPrint(services.allocator, "{s}/{s}{s}", .{ directory, pair.invocation_id, failure.path });
        defer services.allocator.free(path);
        return auditStop(services, id, path, failure.operation, failure.cause);
    }
    return auditStop(services, id, directory, "logging", err);
}

fn auditStop(services: Services, id: []const u8, path: []const u8, operation: []const u8, cause: anyerror) !ExitCode {
    if (services.stderr) |writer| {
        try writer.print("Audit logging failed: {s} ({s}: {s}).\n", .{ path, operation, @errorName(cause) });
        try writer.flush();
    }
    var loaded = services.store.loadState(id) catch |err| {
        if (services.stderr) |writer| try writer.print("Cannot save resumable loop {s}: {s}\n", .{ id, @errorName(err) });
        return .failure;
    };
    defer loaded.deinit();
    var state = loaded.value;
    state.status = .paused;
    state.updated_at_ms = nowMilliseconds(services);
    const diagnostic = try std.fmt.allocPrint(services.allocator, "{s} ({s}: {s})", .{ path, operation, @errorName(cause) });
    defer services.allocator.free(diagnostic);
    state.last_audit_failure = diagnostic;
    services.store.saveState(state) catch |err| {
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

fn runExistingBody(services: Services, run_options: options.RunOptions, id: []const u8, log_pair: *?loop_log.Pair) !ExitCode {
    const allocator = services.allocator;
    var signal_guard = SignalGuard.install();
    defer signal_guard.deinit();
    var initial_state = try services.store.loadState(id);
    defer initial_state.deinit();
    const elapsed_base_seconds = (nowMilliseconds(services) -| initial_state.value.started_at_ms) / 1000;
    var presenter = stream.Presenter.init(allocator, services.stdout, run_options.output_mode, id, run_options.backend);
    presenter.configureStatus(services.io, run_options.model, run_options.max_turns, elapsed_base_seconds);
    defer presenter.deinit();
    try presenter.loopStarted();

    var verifier_unconfirmed_attempts: u8 = 0;
    var budget_wrapup_done = false;
    while (true) {
        var loaded = try services.store.loadState(id);
        const current = loaded.value;
        defer loaded.deinit();

        if (try terminalExit(services, &presenter, current, budget_wrapup_done)) |code| return code;
        if (current.status == .active and current.turns_completed > 0 and budget_wrapup_done) {
            var limited = current;
            return finishBudgetLimited(services, &presenter, &limited, .wrapup_recorded);
        }
        if (signalWasCaught()) return pauseLoop(services, &presenter, id, "Loop paused by SIGINT or SIGTERM.");
        const budget_reason = if (current.status == .active and current.turns_completed > 0)
            reachedBudget(services, current)
        else
            null;
        const is_budget_wrapup = budget_reason != null and !budget_wrapup_done;
        if (is_budget_wrapup) budget_wrapup_done = true;

        const plan = planTurn(current, is_budget_wrapup);
        if (plan.role == .worker and current.turns_completed > 0 and plan.session_id == null) {
            try services.stdout.print("Loop {s} cannot continue: backend did not provide a worker session ID.\n", .{id});
            try services.stdout.flush();
            return .failure;
        }

        const prompt_work = try preparePromptWork(services, allocator, run_options, current, plan, id);
        defer allocator.free(prompt_work.prompt);

        const work = TurnWork{
            .services = services,
            .presenter = &presenter,
            .id = id,
            .log_pair = log_pair,
            .current = current,
            .plan = plan,
            .session_active = prompt_work.session_active,
            .session_prior = prompt_work.session_prior,
            .previous_status = current.status,
            .blocked_strikes_before = current.blocked_strikes,
        };
        const executed = try executeTurnWork(&work, prompt_work.prompt);
        switch (executed) {
            .finished => |code| return code,
            .retry => |retry| {
                var result = retry.run.result.?;
                defer result.deinit();
                if (try applyTurnResult(&work, retry.run, &result, retry.elapsed_ms, &verifier_unconfirmed_attempts)) |code| return code;
            },
        }
    }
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
    switch (current.status) {
        .complete => {
            if (budget_wrapup_done and !current.verify_enabled) {
                var limited = current;
                return try finishBudgetLimited(services, presenter, &limited, .unverified_completion);
            }
            const outcome = current.completion_summary orelse "Loop completed and verification passed.";
            try finishLoop(services, presenter, current.status, current.turns_completed, current.tokens_used, outcome);
            return .ok;
        },
        .blocked => {
            const outcome = current.last_blocker_summary orelse "Loop reached the blocker limit.";
            try finishLoop(services, presenter, current.status, current.turns_completed, current.tokens_used, outcome);
            return .failure;
        },
        .paused, .budget_limited => {
            try finishLoop(services, presenter, current.status, current.turns_completed, current.tokens_used, "Loop is not active.");
            return .failure;
        },
        .active, .verifying => return null,
    }
}

fn planTurn(current: store_mod.LoopState, is_budget_wrapup: bool) TurnPlan {
    const role: store_mod.TurnRole = if (current.status == .verifying) .verifier else .worker;
    const execution = roleSettings(current, role);
    const prompt_kind: prompts.PromptKind = if (role == .verifier)
        .verifier
    else if (current.objective_update_pending)
        .objective_updated
    else if (is_budget_wrapup)
        .budget_limit
    else if (current.turns_completed == 0)
        .initial
    else
        .continuation;
    return .{
        .role = role,
        .turn_number = current.turns_completed +| 1,
        .execution = execution,
        .turn_backend = execution.backend,
        .session_id = if (role == .verifier) null else current.worker_session_id,
        .prompt_kind = prompt_kind,
        .is_budget_wrapup = is_budget_wrapup,
    };
}

fn preparePromptWork(
    services: Services,
    allocator: std.mem.Allocator,
    run_options: options.RunOptions,
    current: store_mod.LoopState,
    plan: TurnPlan,
    id: []const u8,
) !PromptWork {
    var session_active = current.etiquette_active;
    var session_initialized = current.etiquette_initialized or session_active;
    var session_interval = if (session_active) current.etiquette_interval else run_options.etiquette_reminder_every;
    if (session_interval == 0) session_interval = etiquette.default_reminder_every;
    var session_prior = if (session_active) current.etiquette_submissions else 0;
    var session_changed = false;
    var startup_block: ?[]u8 = null;
    defer if (startup_block) |block| allocator.free(block);
    var etiquette_text: ?[]const u8 = null;

    if (plan.role == .verifier) {
        startup_block = try etiquette.loadBlock(allocator, services.io, current.cwd, services.stderr);
        etiquette_text = startup_block;
    } else if (!plan.is_budget_wrapup) {
        if (!session_initialized) {
            startup_block = try etiquette.loadBlock(allocator, services.io, current.cwd, services.stderr);
            session_initialized = true;
            session_interval = run_options.etiquette_reminder_every;
            if (session_interval == 0) session_interval = etiquette.default_reminder_every;
            session_changed = true;
            if (startup_block != null) {
                session_active = true;
                session_prior = 0;
            }
        }
        if (session_active) {
            switch (etiquette.deliveryFor(session_prior, session_interval)) {
                .startup => {
                    if (startup_block == null) startup_block = try etiquette.loadBlock(allocator, services.io, current.cwd, services.stderr);
                    etiquette_text = startup_block;
                },
                .reminder => etiquette_text = etiquette.reminder_sentence,
                .none => {},
            }
        }
    }
    if (session_changed) try persistEtiquetteSnapshot(services, id, .{
        .active = session_active,
        .initialized = session_initialized,
        .interval = session_interval,
        .submissions = session_prior,
    });
    const prompt = try prompts.renderPrompt(allocator, plan.prompt_kind, promptContext(services, current, plan.turn_number, etiquette_text));
    return .{ .prompt = prompt, .session_active = session_active, .session_prior = session_prior };
}

fn turnLogContext(plan: TurnPlan) loop_log.Pair.Context {
    return .{ .turn = plan.turn_number, .role = @tagName(plan.role), .backend = @tagName(plan.turn_backend) };
}

fn executeTurnWork(work: *const TurnWork, prompt: []const u8) !ExecutedTurn {
    const services = work.services;
    const plan = work.plan;
    const current = work.current;
    const allocator = services.allocator;
    const id = work.id;
    const loop_dir = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ services.store.root, std.Io.Dir.path.sep, id });
    defer allocator.free(loop_dir);
    const prompt_file = try std.fmt.allocPrint(allocator, "{s}{c}current_prompt.md", .{ loop_dir, std.Io.Dir.path.sep });
    defer allocator.free(prompt_file);
    var argv = try backend.buildArgv(allocator, plan.execution, loop_dir, plan.session_id, prompt_file);
    defer argv.deinit();
    var child_environment = try backend.buildChildEnvironmentConfigured(allocator, services.io, services.parent_environment, id, current.env, current.path_prepend);
    defer child_environment.deinit();

    const started_ms = nowMilliseconds(services);
    try work.presenter.configureExecution(plan.role, plan.execution.backend, plan.execution.model);
    try work.presenter.turnStarted(plan.turn_number, plan.role, current.tokens_used);
    const log_context = turnLogContext(plan);
    if (work.log_pair.*) |*pair| try pair.recordContext(services.io, id, log_context, "turn_start", "backend turn started");
    var persist_context = PersistSessionContext{ .store = services.store, .loop_id = id };
    var request = backend.TurnRequest{
        .allocator = allocator,
        .io = services.io,
        .backend = plan.turn_backend,
        .argv = argv.items,
        .environ_map = &child_environment.map,
        .loop_id = id,
        .loop_dir = loop_dir,
        .prompt = prompt,
        .cwd = .{ .path = current.cwd },
        .event_context = work.presenter,
        .event_handler = stream.Presenter.eventHandler,
        .child_context = null,
        .on_child_id = childIdChanged,
        .diagnostics = services.stderr,
        .log_pair = if (work.log_pair.*) |*pair| pair else null,
        .log_context = log_context,
    };
    if (plan.role == .worker) {
        request.session_context = &persist_context;
        request.on_session_id = PersistSessionContext.persist;
    }
    const retry_result = runWithRetries(services, request, if (work.log_pair.*) |*pair| pair else null, log_context) catch |err| {
        if (work.log_pair.*) |*pair| {
            if (pair.failure != null) return error.AuditLogFailure;
        }
        if (signalWasCaught()) return .{ .finished = try pauseLoop(services, work.presenter, id, "Loop paused by SIGINT or SIGTERM.") };
        if (plan.is_budget_wrapup) {
            var limited = current;
            return .{ .finished = try finishBudgetLimited(services, work.presenter, &limited, .wrapup_failed) };
        }
        try services.stdout.print("Loop {s} backend turn failed: {s}\n", .{ id, @errorName(err) });
        try services.stdout.flush();
        return .{ .finished = .failure };
    };
    if (retry_result.interrupted and retry_result.result == null) {
        return .{ .finished = try pauseLoop(services, work.presenter, id, "Loop paused by SIGINT or SIGTERM during retry backoff.") };
    }
    try work.presenter.checkError();
    const elapsed_ms = nowMilliseconds(services) -| started_ms;
    return .{ .retry = .{ .run = retry_result, .elapsed_ms = elapsed_ms } };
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
    var after_turn_parsed = try services.store.loadState(work.id);
    defer after_turn_parsed.deinit();
    var after_turn = after_turn_parsed.value;
    after_turn.turns_completed +|= 1;
    after_turn.tokens_used +|= result.tokens_used;
    const log_context = turnLogContext(plan);
    if (work.log_pair.*) |*pair| {
        if (result.session_id) |session| try pair.recordContext(services.io, work.id, log_context, "session", session);
        const totals = try std.fmt.allocPrint(services.allocator, "turn={d} total={d}", .{ result.tokens_used, after_turn.tokens_used });
        defer services.allocator.free(totals);
        try pair.recordContext(services.io, work.id, log_context, "tokens", totals);
        try pair.recordContext(services.io, work.id, log_context, "turn_end", @tagName(after_turn.status));
        try pair.sync(services.io, .turn_sync);
    }
    after_turn.updated_at_ms = nowMilliseconds(services);
    if (plan.role == .worker) after_turn.objective_update_pending = false;
    if (plan.role == .worker and after_turn.status == .active) {
        if (after_turn.blocked_strikes == work.blocked_strikes_before) {
            after_turn.blocked_strikes = 0;
            after_turn.last_blocker_summary = null;
        }
    }
    const wrapup_claimed_unverified_completion = plan.is_budget_wrapup and plan.role == .worker and after_turn.status == .complete and !after_turn.verify_enabled;
    if (plan.is_budget_wrapup and plan.role == .worker and after_turn.status != .verifying and
        !(after_turn.status == .complete and after_turn.verify_enabled))
    {
        after_turn.status = .budget_limited;
    }
    const verifier_exited_without_verdict = plan.role == .verifier and after_turn.status == .verifying and result.exit_code != 0 and !result.was_interrupted;
    const interrupted = retry.interrupted or result.was_interrupted;
    applyScheduledWorkerEtiquette(&after_turn, plan.role, work.session_active, work.session_prior, plan.is_budget_wrapup);
    if ((result.exit_code != 0 or interrupted or retry.exhausted) and !verifier_exited_without_verdict) {
        return try recordTurnFailure(work, &after_turn, result, &retry, elapsed_ms);
    }
    try recordTurnSuccess(work, &after_turn, result, elapsed_ms);
    if (plan.is_budget_wrapup and after_turn.status == .budget_limited) {
        const reason: BudgetFinish = if (wrapup_claimed_unverified_completion) .unverified_completion else .wrapup_recorded;
        return try finishBudgetLimited(services, work.presenter, &after_turn, reason);
    }
    return try handleVerifierDisposition(work, &after_turn, verifier_unconfirmed_attempts);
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
    try services.store.appendTurnLog(work.id, .{
        .turn = plan.turn_number,
        .role = plan.role,
        .backend = plan.turn_backend,
        .session_id = if (plan.role == .worker) after_turn.worker_session_id else result.session_id,
        .tokens_delta = result.tokens_used,
        .duration_ms = elapsed_ms,
        .outcome = .@"error",
        .summary = summary,
    });
    try services.store.saveState(after_turn.*);
    if (after_turn.status != work.previous_status) {
        if (work.log_pair.*) |*pair| try pair.recordContext(services.io, work.id, turnLogContext(plan), "status", @tagName(after_turn.status));
        try work.presenter.statusChanged(work.previous_status, after_turn.status);
    }
    try work.presenter.turnCompleted(after_turn.status, result.tokens_used, elapsed_ms);
    if (interrupted or retry.exhausted) return try pauseLoop(services, work.presenter, work.id, summary);
    if (plan.is_budget_wrapup and plan.role == .worker and after_turn.status != .blocked) {
        return try finishBudgetLimited(services, work.presenter, after_turn, .wrapup_failed);
    }
    try finishLoop(services, work.presenter, after_turn.status, after_turn.turns_completed, after_turn.tokens_used, summary);
    return .failure;
}

fn recordTurnSuccess(
    work: *const TurnWork,
    after_turn: *store_mod.LoopState,
    result: *const backend.TurnExecutionResult,
    elapsed_ms: u64,
) !void {
    const services = work.services;
    const plan = work.plan;
    const outcome = if (plan.role == .worker and after_turn.blocked_strikes > work.blocked_strikes_before)
        store_mod.TurnOutcome.blocked
    else
        turnOutcome(plan.role, after_turn.status);
    try services.store.appendTurnLog(work.id, .{
        .turn = plan.turn_number,
        .role = plan.role,
        .backend = plan.turn_backend,
        .session_id = if (plan.role == .worker) after_turn.worker_session_id else result.session_id,
        .tokens_delta = result.tokens_used,
        .duration_ms = elapsed_ms,
        .outcome = outcome,
        .summary = result.last_assistant_text orelse "",
    });
    if (plan.role == .worker and plan.prompt_kind == .continuation) after_turn.last_verifier_feedback = null;
    try services.store.saveState(after_turn.*);
    if (after_turn.status != work.previous_status) {
        if (work.log_pair.*) |*pair| try pair.recordContext(services.io, work.id, turnLogContext(plan), "status", @tagName(after_turn.status));
        try work.presenter.statusChanged(work.previous_status, after_turn.status);
    }
    try work.presenter.turnCompleted(after_turn.status, result.tokens_used, elapsed_ms);
}

fn handleVerifierDisposition(
    work: *const TurnWork,
    after_turn: *const store_mod.LoopState,
    verifier_unconfirmed_attempts: *u8,
) !?ExitCode {
    const services = work.services;
    if (work.plan.role == .verifier) {
        if (after_turn.status == .complete) return null;
        if (after_turn.status == .active) {
            verifier_unconfirmed_attempts.* = 0;
            return null;
        }
        if (after_turn.status == .verifying) {
            verifier_unconfirmed_attempts.* += 1;
            if (verifier_unconfirmed_attempts.* < 2) return null;
            var retry_state_parsed = try services.store.loadState(work.id);
            defer retry_state_parsed.deinit();
            var retry_state = retry_state_parsed.value;
            retry_state.status = .active;
            retry_state.blocked_strikes = 0;
            retry_state.last_verifier_feedback = "Verifier exited without calling 'matcha loop verify'. Retry the verifier or address its findings, then report completion again.";
            retry_state.updated_at_ms = nowMilliseconds(services);
            try services.store.saveState(retry_state);
            try work.presenter.statusChanged(.verifying, .active);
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

fn runWithRetries(services: Services, request: backend.TurnRequest, log_pair: ?*loop_log.Pair, log_context: loop_log.Pair.Context) !RetryRun {
    const delays_ms = [_]u64{ 5000, 15000, 45000 };
    var retry_index: usize = 0;
    while (true) {
        if (signalWasCaught()) return .{ .interrupted = true };
        if (log_pair) |pair| {
            var attempt_context = log_context;
            attempt_context.attempt = @intCast(retry_index + 1);
            try pair.recordContext(services.io, request.loop_id, attempt_context, "attempt_start", "backend attempt started");
        }
        var attempt_request = request;
        attempt_request.log_context = log_context;
        attempt_request.log_context.attempt = @intCast(retry_index + 1);
        var result = try services.runner.runTurn(attempt_request);
        var result_owned = true;
        errdefer if (result_owned) result.deinit();
        if (log_pair) |pair| {
            var attempt_context = log_context;
            attempt_context.attempt = @intCast(retry_index + 1);
            try pair.recordContext(services.io, request.loop_id, attempt_context, "attempt_end", if (result.exit_code == 0) "success" else "failure");
        }
        if (result.exit_code == 0 and !result.was_interrupted) return .{ .result = result };
        if (result.was_interrupted or signalWasCaught()) return .{ .result = result, .interrupted = true };
        if (retry_index == delays_ms.len) return .{ .result = result, .exhausted = true };

        result.deinit();
        result_owned = false;
        const delay_ms = delays_ms[retry_index];
        retry_index += 1;
        if (services.sleeper) |sleeper| {
            sleeper.sleep(services.io, delay_ms) catch |err| {
                if (signalWasCaught()) return .{ .interrupted = true };
                return err;
            };
        } else {
            var remaining_ms = delay_ms;
            while (remaining_ms > 0 and !signalWasCaught()) {
                const slice_ms = @min(remaining_ms, 100);
                const duration: std.Io.Clock.Duration = .{
                    .raw = .{ .nanoseconds = @as(i96, @intCast(slice_ms)) * std.time.ns_per_ms },
                    .clock = .awake,
                };
                duration.sleep(services.io) catch |err| {
                    if (signalWasCaught()) return .{ .interrupted = true };
                    return err;
                };
                remaining_ms -= slice_ms;
            }
        }
        if (signalWasCaught()) return .{ .interrupted = true };
    }
}

fn pauseLoop(services: Services, presenter: *stream.Presenter, id: []const u8, reason: []const u8) !ExitCode {
    var parsed = try services.store.loadState(id);
    defer parsed.deinit();
    var state = parsed.value;
    if (state.status == .complete) {
        try finishLoop(services, presenter, state.status, state.turns_completed, state.tokens_used, state.completion_summary orelse "Loop completed.");
        return .ok;
    }
    const previous = state.status;
    state.status = .paused;
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(state);
    if (previous != .paused) try presenter.statusChanged(previous, .paused);

    const resume_hint = try std.fmt.allocPrint(services.allocator, "Resume: matcha loop resume {s}", .{id});
    defer services.allocator.free(resume_hint);
    try services.stdout.writeAll(reason);
    try services.stdout.writeByte('\n');
    try services.stdout.print("{s}\n", .{resume_hint});
    var outcome = std.Io.Writer.Allocating.init(services.allocator);
    defer outcome.deinit();
    try outcome.writer.print("{s}. {s}", .{ reason, resume_hint });
    if (state.worker_session_id) |session_id| {
        const native = try backend.formatNativeResumeCommand(services.allocator, state.backend, state.backend_bin, session_id);
        defer services.allocator.free(native);
        try services.stdout.print("Attach: {s}\n", .{native});
        try outcome.writer.print(". Attach: {s}", .{native});
    }
    try services.stdout.flush();
    try finishLoop(services, presenter, .paused, state.turns_completed, state.tokens_used, outcome.written());
    return .failure;
}

fn finishLoop(services: Services, presenter: *stream.Presenter, status: store_mod.LoopStatus, turns: u32, tokens: u64, outcome: []const u8) !void {
    var state = try services.store.loadState(presenter.loop_id);
    defer state.deinit();
    const history = services.store.readRecentTurnLog(presenter.loop_id, 100) catch try services.allocator.dupe(u8, "");
    defer services.allocator.free(history);
    const summary = try loop_summary.render(services.allocator, state.value, history);
    defer services.allocator.free(summary);
    presenter.final_summary = summary;
    defer presenter.final_summary = null;
    try presenter.loopFinished(status, turns, tokens, outcome);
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
    var parsed = try services.store.loadState(id);
    defer parsed.deinit();
    var state = parsed.value;
    state.etiquette_active = snapshot.active;
    state.etiquette_initialized = snapshot.initialized;
    state.etiquette_interval = snapshot.interval;
    state.etiquette_submissions = snapshot.submissions;
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(state);
}

fn promptContext(services: Services, state: store_mod.LoopState, turn_number: u32, etiquette_text: ?[]const u8) prompts.PromptContext {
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
        .blocked_strikes = state.blocked_strikes,
        .last_blocker_summary = state.last_blocker_summary,
        .last_verifier_feedback = state.last_verifier_feedback,
        .worker_completion_summary = state.completion_summary,
        .etiquette = etiquette_text,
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
    state.updated_at_ms = nowMilliseconds(services);
    try services.store.saveState(state.*);
    if (previous != state.status) try presenter.statusChanged(previous, state.status);
    const outcome = switch (reason) {
        .wrapup_recorded => "Budget reached; wrap-up recorded.",
        .wrapup_failed => "Budget reached; wrap-up turn failed.",
        .unverified_completion => "Budget reached; completion was not independently verified.",
    };
    const elapsed_seconds = (nowMilliseconds(services) -| state.started_at_ms) / 1000;
    const summary = try std.fmt.allocPrint(services.allocator, "{s} Turns: {d}. Tokens: {d}. Elapsed: {d}s. Resume with: matcha loop resume {s}", .{
        outcome,
        state.turns_completed,
        state.tokens_used,
        elapsed_seconds,
        state.id,
    });
    defer services.allocator.free(summary);
    try finishLoop(services, presenter, state.status, state.turns_completed, state.tokens_used, summary);
    return .failure;
}

fn turnOutcome(role: store_mod.TurnRole, status: store_mod.LoopStatus) store_mod.TurnOutcome {
    if (role == .verifier) return if (status == .complete) .verifier_pass else if (status == .active) .verifier_fail else .@"error";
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
}

const PersistSessionContext = struct {
    store: *store_mod.Store,
    loop_id: []const u8,

    fn persist(context: ?*anyopaque, session_id: []const u8) anyerror!void {
        const self: *PersistSessionContext = @ptrCast(@alignCast(context.?));
        var parsed = try self.store.loadState(self.loop_id);
        defer parsed.deinit();
        var state = parsed.value;
        state.worker_session_id = session_id;
        state.updated_at_ms = @intCast(@max(0, std.Io.Clock.real.now(self.store.io).toMilliseconds()));
        try self.store.saveState(state);
    }
};
