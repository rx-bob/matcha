const std = @import("std");
const errors = @import("errors.zig");
const etiquette = @import("etiquette.zig");

pub const BackendKind = enum { codex, droid, agy };
pub const SandboxPolicy = enum { @"read-only", @"workspace-write", @"danger-full-access", @"backend-default" };
pub const OutputMode = enum { live, quiet, json };
pub const LoopStatus = enum { complete, blocked };
pub const EnvEntry = struct { key: []const u8, value: []const u8 };

pub const VerifierOptions = struct {
    model: ?[]const u8 = null,
    model_explicit: bool = false,
    backend_bin: ?[]const u8 = null,
    backend_bin_explicit: bool = false,
    reasoning_effort: ?[]const u8 = null,
    reasoning_explicit: bool = false,
    args: []const []const u8 = &.{},
    args_explicit: bool = false,
};

pub const RunOptions = struct {
    backend: BackendKind,
    backend_bin: ?[]const u8 = null,
    backend_explicit: bool = false,
    verifier: ?BackendKind = null,
    verifier_explicit: bool = false,
    verifier_options: VerifierOptions = .{},
    verify_enabled: bool = true,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    env: []const EnvEntry = &.{},
    env_files: []const []const u8 = &.{},
    path_prepend: []const []const u8 = &.{},
    path_prepend_explicit: bool = false,
    yolo: bool = false,
    sandbox: ?SandboxPolicy = null,
    max_turns: ?u32 = null,
    turn_limit_explicit: bool = false,
    token_budget: ?u64 = null,
    timeout_seconds: ?u64 = null,
    output_mode: OutputMode = .live,
    prompt: []const u8,
    prompt_explicit: bool = false,
    extra_args_explicit: bool = false,
    prompt_file: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    log_dir: ?[]const u8 = null,
    extra_backend_args: []const []const u8 = &.{},
    /// Sampled from user-level etiquette.reminder_every when a session activates.
    etiquette_reminder_every: u32 = etiquette.default_reminder_every,
};

/// Only for a successful parser result; runtime/resolved options have other owners.
pub fn deinitParsedRun(allocator: std.mem.Allocator, run: RunOptions) void {
    allocator.free(run.prompt);
    allocator.free(run.verifier_options.args);
    allocator.free(run.env);
    allocator.free(run.env_files);
    allocator.free(run.path_prepend);
}

pub const ResumeOptions = struct {
    id: ?[]const u8 = null,
    last: bool = false,
    objective: ?[]const u8 = null,
    sandbox: ?SandboxPolicy = null,
    yolo: bool = false,
    env: []const EnvEntry = &.{},
    env_files: []const []const u8 = &.{},
    path_prepend: []const []const u8 = &.{},
    path_prepend_explicit: bool = false,
    backend_bin: ?[]const u8 = null,
    verifier_bin: ?[]const u8 = null,
    verifier_bin_explicit: bool = false,
    model: ?[]const u8 = null,
    model_explicit: bool = false,
    verifier_model: ?[]const u8 = null,
    verifier_model_explicit: bool = false,
    reasoning_effort: ?[]const u8 = null,
    reasoning_explicit: bool = false,
    verifier_reasoning_effort: ?[]const u8 = null,
    verifier_reasoning_explicit: bool = false,
    log_dir: ?[]const u8 = null,
};

pub fn deinitParsedResume(allocator: std.mem.Allocator, parsed: ResumeOptions) void {
    allocator.free(parsed.env);
    allocator.free(parsed.env_files);
    allocator.free(parsed.path_prepend);
}
pub const ShowOptions = struct { id: ?[]const u8 = null };
pub const UpdateOptions = struct { id: ?[]const u8 = null, status: LoopStatus, summary: ?[]const u8 = null };
pub const VerifyOptions = struct { id: ?[]const u8 = null, passed: bool, reason: ?[]const u8 = null };

pub const LoopCommand = union(enum) {
    run: RunOptions,
    @"resume": ResumeOptions,
    list,
    show: ShowOptions,
    update: UpdateOptions,
    verify: VerifyOptions,
    config,
    help,
};

pub const LoopCommandResult = union(enum) { ok: LoopCommand, err: errors.CliError };

pub fn parseLoopCommand(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdin_is_tty: bool,
    stdin_bytes: []const u8,
) LoopCommandResult {
    if (args.len > 0 and isReserved(args[0])) return parseSubcommand(allocator, args);
    return parseRun(allocator, args, stdin_is_tty, stdin_bytes);
}

fn isReserved(arg: []const u8) bool {
    const names = [_][]const u8{ "resume", "list", "show", "update", "verify", "config", "help", "--help", "-h" };
    for (names) |name| if (std.mem.eql(u8, arg, name)) return true;
    return false;
}

fn parseBackend(value: []const u8) ?BackendKind {
    if (std.mem.eql(u8, value, "codex")) return .codex;
    if (std.mem.eql(u8, value, "droid")) return .droid;
    if (std.mem.eql(u8, value, "agy")) return .agy;
    return null;
}

fn parseRun(allocator: std.mem.Allocator, args: []const []const u8, stdin_is_tty: bool, stdin_bytes: []const u8) LoopCommandResult {
    var backend: BackendKind = .codex;
    var backend_explicit = false;
    var backend_bin: ?[]const u8 = null;
    var verifier: ?BackendKind = null;
    var verifier_options: VerifierOptions = .{};
    var verifier_args: std.ArrayList([]const u8) = .empty;
    defer verifier_args.deinit(allocator);
    var env_entries: std.ArrayList(EnvEntry) = .empty;
    defer env_entries.deinit(allocator);
    var env_files: std.ArrayList([]const u8) = .empty;
    defer env_files.deinit(allocator);
    var path_entries: std.ArrayList([]const u8) = .empty;
    defer path_entries.deinit(allocator);
    var path_prepend_explicit = false;
    var no_verify = false;
    var model: ?[]const u8 = null;
    var reasoning_effort: ?[]const u8 = null;
    var yolo = false;
    var sandbox: ?SandboxPolicy = null;
    var max_turns: ?u32 = null;
    var turn_limit_explicit = false;
    var token_budget: ?u64 = null;
    var timeout_seconds: ?u64 = null;
    var output_mode: OutputMode = .live;
    var quiet_set = false;
    var json_set = false;
    var prompt_parts: std.ArrayList([]const u8) = .empty;
    defer prompt_parts.deinit(allocator);
    var positional = false;
    var prompt_file: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    var log_dir: ?[]const u8 = null;
    var extra_args_explicit = false;
    var extra_args: []const []const u8 = &.{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i + 1 == args.len and needsValue(arg)) return .{ .err = .{ .missing_value = arg } };
        if (std.mem.eql(u8, arg, "--")) {
            extra_args_explicit = true;
            extra_args = args[i + 1 ..];
            break;
        }
        if (optionValue(args, &i, "--env")) |value| {
            const entry = parseEnvAssignment(value) orelse return .{ .err = .{ .invalid_loop_arguments = "--env requires KEY=VALUE with a valid name" } };
            env_entries.append(allocator, entry) catch return outOfMemory();
        } else if (optionValue(args, &i, "--env-file")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--env-file" } };
            env_files.append(allocator, value) catch return outOfMemory();
        } else if (optionValue(args, &i, "--path-prepend")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--path-prepend" } };
            path_prepend_explicit = true;
            path_entries.append(allocator, value) catch return outOfMemory();
        } else if (optionValue(args, &i, "--reasoning-effort")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--reasoning-effort" } };
            reasoning_effort = value;
        } else if (optionValue(args, &i, "--verifier-reasoning-effort")) |value| {
            verifier_options.reasoning_explicit = true;
            verifier_options.reasoning_effort = if (value.len == 0) null else value;
        } else if (std.mem.eql(u8, arg, "--verifier-model") or std.mem.startsWith(u8, arg, "--verifier-model=")) {
            const value = if (std.mem.startsWith(u8, arg, "--verifier-model=")) arg["--verifier-model=".len..] else blk: {
                i += 1;
                break :blk if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            };
            verifier_options.model_explicit = true;
            verifier_options.model = if (value.len == 0) null else value;
        } else if (std.mem.eql(u8, arg, "--verifier-bin") or std.mem.startsWith(u8, arg, "--verifier-bin=")) {
            const value = if (std.mem.startsWith(u8, arg, "--verifier-bin=")) arg["--verifier-bin=".len..] else blk: {
                i += 1;
                break :blk if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            };
            verifier_options.backend_bin_explicit = true;
            verifier_options.backend_bin = if (value.len == 0) null else value;
        } else if (std.mem.eql(u8, arg, "--verifier-arg") or std.mem.startsWith(u8, arg, "--verifier-arg=")) {
            const value = if (std.mem.startsWith(u8, arg, "--verifier-arg=")) arg["--verifier-arg=".len..] else blk: {
                i += 1;
                break :blk if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            };
            verifier_options.args_explicit = true;
            verifier_args.append(allocator, value) catch return .{ .err = .{ .invalid_loop_arguments = "out of memory" } };
        } else if (std.mem.eql(u8, arg, "--backend-bin")) {
            i += 1;
            backend_bin = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            if (backend_bin.?.len == 0) return .{ .err = .{ .missing_value = arg } };
        } else if (std.mem.startsWith(u8, arg, "--backend-bin=")) {
            backend_bin = arg["--backend-bin=".len..];
            if (backend_bin.?.len == 0) return .{ .err = .{ .missing_value = "--backend-bin" } };
        } else if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            config_path = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            config_path = arg["--config=".len..];
            if (config_path.?.len == 0) return .{ .err = .{ .missing_value = "--config" } };
        } else if (std.mem.eql(u8, arg, "--log-dir")) {
            i += 1;
            log_dir = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
        } else if (std.mem.startsWith(u8, arg, "--log-dir=")) {
            log_dir = arg["--log-dir=".len..];
            if (log_dir.?.len == 0) return .{ .err = .{ .missing_value = "--log-dir" } };
        } else if (std.mem.eql(u8, arg, "--prompt-file")) {
            i += 1;
            prompt_file = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
        } else if (std.mem.startsWith(u8, arg, "--prompt-file=")) {
            prompt_file = arg["--prompt-file=".len..];
            if (prompt_file.?.len == 0) return .{ .err = .{ .missing_value = "--prompt-file" } };
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--backend")) {
            i += 1;
            const value = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            backend = parseBackend(value) orelse return .{ .err = .{ .unknown_backend = value } };
            backend_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--backend=")) {
            const value = arg["--backend=".len..];
            backend = parseBackend(value) orelse return .{ .err = .{ .unknown_backend = value } };
            backend_explicit = true;
        } else if (std.mem.eql(u8, arg, "--verifier")) {
            i += 1;
            const value = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            verifier = parseBackend(value) orelse return .{ .err = .{ .unknown_backend = value } };
        } else if (std.mem.startsWith(u8, arg, "--verifier=")) {
            const value = arg["--verifier=".len..];
            verifier = parseBackend(value) orelse return .{ .err = .{ .unknown_backend = value } };
        } else if (std.mem.eql(u8, arg, "--no-verify")) {
            no_verify = true;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--model")) {
            i += 1;
            model = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
        } else if (std.mem.startsWith(u8, arg, "--model=")) {
            model = arg["--model=".len..];
        } else if (std.mem.eql(u8, arg, "--sandbox")) {
            i += 1;
            const value = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            sandbox = std.meta.stringToEnum(SandboxPolicy, value) orelse return .{ .err = .{ .invalid_loop_arguments = "--sandbox requires read-only, workspace-write, danger-full-access, or backend-default" } };
        } else if (std.mem.startsWith(u8, arg, "--sandbox=")) {
            sandbox = std.meta.stringToEnum(SandboxPolicy, arg["--sandbox=".len..]) orelse return .{ .err = .{ .invalid_loop_arguments = "--sandbox requires read-only, workspace-write, danger-full-access, or backend-default" } };
        } else if (std.mem.eql(u8, arg, "--yolo")) {
            yolo = true;
        } else if (std.mem.eql(u8, arg, "--max-turns")) {
            i += 1;
            const value = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            max_turns = parseInteger(u32, value) orelse return .{ .err = .{ .invalid_number = value } };
            turn_limit_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--max-turns=")) {
            const value = arg["--max-turns=".len..];
            max_turns = parseInteger(u32, value) orelse return .{ .err = .{ .invalid_number = value } };
            turn_limit_explicit = true;
        } else if (std.mem.eql(u8, arg, "--unlimited")) {
            max_turns = null;
            turn_limit_explicit = true;
        } else if (std.mem.eql(u8, arg, "--token-budget")) {
            i += 1;
            const value = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            token_budget = parseInteger(u64, value) orelse return .{ .err = .{ .invalid_number = value } };
        } else if (std.mem.startsWith(u8, arg, "--token-budget=")) {
            const value = arg["--token-budget=".len..];
            token_budget = parseInteger(u64, value) orelse return .{ .err = .{ .invalid_number = value } };
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            i += 1;
            const value = if (i < args.len) args[i] else return .{ .err = .{ .missing_value = arg } };
            timeout_seconds = parseDuration(value) orelse return .{ .err = .{ .invalid_duration = value } };
        } else if (std.mem.startsWith(u8, arg, "--timeout=")) {
            const value = arg["--timeout=".len..];
            timeout_seconds = parseDuration(value) orelse return .{ .err = .{ .invalid_duration = value } };
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            output_mode = .quiet;
            quiet_set = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            output_mode = .json;
            json_set = true;
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            return .{ .err = .{ .unknown_option = arg } };
        } else {
            positional = true;
            prompt_parts.append(allocator, arg) catch return .{ .err = .{ .invalid_loop_arguments = "out of memory" } };
        }
    }

    if (sandbox != null and yolo) return .{ .err = .{ .invalid_loop_arguments = "--sandbox cannot be combined with --yolo" } };
    if (no_verify and (verifier != null or verifier_options.model_explicit or verifier_options.backend_bin_explicit or verifier_options.reasoning_explicit or verifier_options.args_explicit)) return .{ .err = .{ .invalid_loop_arguments = "verifier options cannot be combined with --no-verify" } };
    if (quiet_set and json_set) return .{ .err = .{ .invalid_loop_arguments = "--quiet cannot be combined with --json" } };

    if (prompt_parts.items.len > 0 and prompt_file != null) return .{ .err = .{ .invalid_loop_arguments = "positional prompt and --prompt-file cannot be combined" } };
    var prompt: []const u8 = "";
    if (prompt_parts.items.len > 0) {
        prompt = std.mem.join(allocator, " ", prompt_parts.items) catch return .{ .err = .{ .invalid_loop_arguments = "out of memory" } };
    } else if (prompt_file == null and !stdin_is_tty and stdin_bytes.len > 0) {
        const trimmed = std.mem.trim(u8, stdin_bytes, " \t\r\n");
        if (trimmed.len == 0) return .{ .err = .missing_prompt };
        prompt = allocator.dupe(u8, trimmed) catch return .{ .err = .{ .invalid_loop_arguments = "out of memory" } };
    }

    verifier_options.args = verifier_args.toOwnedSlice(allocator) catch {
        allocator.free(prompt);
        return .{ .err = .{ .invalid_loop_arguments = "out of memory" } };
    };
    const owned_env = env_entries.toOwnedSlice(allocator) catch {
        allocator.free(prompt);
        allocator.free(verifier_options.args);
        return outOfMemory();
    };
    const owned_files = env_files.toOwnedSlice(allocator) catch {
        allocator.free(prompt);
        allocator.free(verifier_options.args);
        allocator.free(owned_env);
        return outOfMemory();
    };
    const owned_paths = path_entries.toOwnedSlice(allocator) catch {
        allocator.free(prompt);
        allocator.free(verifier_options.args);
        allocator.free(owned_env);
        allocator.free(owned_files);
        return outOfMemory();
    };

    return .{ .ok = .{ .run = .{
        .backend = backend,
        .backend_explicit = backend_explicit,
        .backend_bin = backend_bin,
        .verifier = verifier,
        .verifier_explicit = verifier != null,
        .verifier_options = verifier_options,
        .verify_enabled = !no_verify,
        .model = model,
        .reasoning_effort = reasoning_effort,
        .env = owned_env,
        .env_files = owned_files,
        .path_prepend = owned_paths,
        .path_prepend_explicit = path_prepend_explicit,
        .yolo = yolo,
        .sandbox = sandbox,
        .max_turns = max_turns,
        .turn_limit_explicit = turn_limit_explicit,
        .token_budget = token_budget,
        .timeout_seconds = timeout_seconds,
        .output_mode = output_mode,
        .prompt = prompt,
        .prompt_explicit = positional,
        .extra_args_explicit = extra_args_explicit,
        .prompt_file = prompt_file,
        .config_path = config_path,
        .log_dir = log_dir,
        .extra_backend_args = extra_args,
    } } };
}

fn parseSubcommand(allocator: std.mem.Allocator, args: []const []const u8) LoopCommandResult {
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        if (args.len != 1) return extra(args[1]);
        return .{ .ok = .help };
    }
    if (std.mem.eql(u8, cmd, "list")) {
        if (args.len != 1) return extra(args[1]);
        return .{ .ok = .list };
    }
    if (std.mem.eql(u8, cmd, "config")) {
        if (args.len != 1) return extra(args[1]);
        return .{ .ok = .config };
    }
    if (std.mem.eql(u8, cmd, "show")) {
        if (args.len > 2 or (args.len == 2 and std.mem.startsWith(u8, args[1], "-"))) return .{ .err = .{ .invalid_loop_arguments = "show accepts at most one loop id" } };
        return .{ .ok = .{ .show = .{ .id = if (args.len == 2) args[1] else null } } };
    }
    if (std.mem.eql(u8, cmd, "resume")) return parseResume(allocator, args);
    if (std.mem.eql(u8, cmd, "update")) return parseUpdate(args);
    return parseVerify(args);
}

fn parseResume(allocator: std.mem.Allocator, args: []const []const u8) LoopCommandResult {
    var o: ResumeOptions = .{};
    var env_entries: std.ArrayList(EnvEntry) = .empty;
    defer env_entries.deinit(allocator);
    var env_files: std.ArrayList([]const u8) = .empty;
    defer env_files.deinit(allocator);
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    var i: usize = 1;
    if (i < args.len and !std.mem.startsWith(u8, args[i], "-")) {
        o.id = args[i];
        i += 1;
    }
    if (i < args.len and std.mem.eql(u8, args[i], "--last")) {
        if (o.id != null) return .{ .err = .{ .invalid_loop_arguments = "resume accepts id or --last" } };
        o.last = true;
        i += 1;
    }
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i + 1 == args.len and needsValue(arg)) return .{ .err = .{ .missing_value = arg } };
        if (optionValue(args, &i, "--env")) |value| {
            const entry = parseEnvAssignment(value) orelse return .{ .err = .{ .invalid_loop_arguments = "--env requires KEY=VALUE with a valid name" } };
            env_entries.append(allocator, entry) catch return outOfMemory();
        } else if (optionValue(args, &i, "--env-file")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--env-file" } };
            env_files.append(allocator, value) catch return outOfMemory();
        } else if (optionValue(args, &i, "--path-prepend")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--path-prepend" } };
            o.path_prepend_explicit = true;
            paths.append(allocator, value) catch return outOfMemory();
        } else if (optionValue(args, &i, "--backend-bin")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--backend-bin" } };
            o.backend_bin = value;
        } else if (optionValue(args, &i, "--verifier-bin")) |value| {
            o.verifier_bin_explicit = true;
            o.verifier_bin = if (value.len == 0) null else value;
        } else if (optionValue(args, &i, "--model")) |value| {
            o.model_explicit = true;
            o.model = if (value.len == 0) null else value;
        } else if (optionValue(args, &i, "--verifier-model")) |value| {
            o.verifier_model_explicit = true;
            o.verifier_model = if (value.len == 0) null else value;
        } else if (optionValue(args, &i, "--reasoning-effort")) |value| {
            o.reasoning_explicit = true;
            o.reasoning_effort = if (value.len == 0) null else value;
        } else if (optionValue(args, &i, "--verifier-reasoning-effort")) |value| {
            o.verifier_reasoning_explicit = true;
            o.verifier_reasoning_effort = if (value.len == 0) null else value;
        } else if (optionValue(args, &i, "--log-dir")) |value| {
            if (value.len == 0) return .{ .err = .{ .missing_value = "--log-dir" } };
            o.log_dir = value;
        } else if (std.mem.eql(u8, arg, "--objective")) {
            i += 1;
            if (i >= args.len or o.objective != null) return .{ .err = .{ .invalid_loop_arguments = "--objective requires one value" } };
            o.objective = args[i];
        } else if (std.mem.eql(u8, arg, "--sandbox")) {
            i += 1;
            if (i >= args.len) return .{ .err = .{ .missing_value = "--sandbox" } };
            o.sandbox = std.meta.stringToEnum(SandboxPolicy, args[i]) orelse return .{ .err = .{ .invalid_loop_arguments = "--sandbox requires read-only, workspace-write, danger-full-access, or backend-default" } };
        } else if (std.mem.startsWith(u8, arg, "--sandbox=")) {
            o.sandbox = std.meta.stringToEnum(SandboxPolicy, arg["--sandbox=".len..]) orelse return .{ .err = .{ .invalid_loop_arguments = "--sandbox requires read-only, workspace-write, danger-full-access, or backend-default" } };
        } else if (std.mem.eql(u8, arg, "--yolo")) {
            o.yolo = true;
        } else return .{ .err = .{ .unknown_option = arg } };
    }
    if (o.sandbox != null and o.yolo) return .{ .err = .{ .invalid_loop_arguments = "--sandbox cannot be combined with --yolo" } };
    o.env = env_entries.toOwnedSlice(allocator) catch return outOfMemory();
    o.env_files = env_files.toOwnedSlice(allocator) catch {
        allocator.free(o.env);
        return outOfMemory();
    };
    o.path_prepend = paths.toOwnedSlice(allocator) catch {
        allocator.free(o.env);
        allocator.free(o.env_files);
        return outOfMemory();
    };
    return .{ .ok = .{ .@"resume" = o } };
}

fn optionValue(args: []const []const u8, index: *usize, name: []const u8) ?[]const u8 {
    const arg = args[index.*];
    if (std.mem.eql(u8, arg, name)) {
        if (index.* + 1 >= args.len) return null;
        index.* += 1;
        return args[index.*];
    }
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') return arg[name.len + 1 ..];
    return null;
}

fn needsValue(arg: []const u8) bool {
    for ([_][]const u8{ "--env", "--env-file", "--path-prepend", "--backend-bin", "--verifier-bin", "--model", "--verifier-model", "--reasoning-effort", "--verifier-reasoning-effort", "--log-dir" }) |name| {
        if (std.mem.eql(u8, arg, name)) return true;
    }
    return false;
}

pub fn parseEnvAssignment(value: []const u8) ?EnvEntry {
    const separator = std.mem.indexOfScalar(u8, value, '=') orelse return null;
    const key = value[0..separator];
    if (!validEnvKey(key)) return null;
    return .{ .key = key, .value = value[separator + 1 ..] };
}

pub fn validEnvKey(key: []const u8) bool {
    if (key.len == 0 or std.ascii.eqlIgnoreCase(key, "MATCHA_LOOP_ID")) return false;
    for (key, 0..) |byte, index| {
        if (index == 0 and !std.ascii.isAlphabetic(byte) and byte != '_') return false;
        if (index > 0 and !std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn outOfMemory() LoopCommandResult {
    return .{ .err = .{ .invalid_loop_arguments = "out of memory" } };
}

fn parseUpdate(args: []const []const u8) LoopCommandResult {
    var id: ?[]const u8 = null;
    var status: ?LoopStatus = null;
    var summary: ?[]const u8 = null;
    var i: usize = 1;
    if (i < args.len and !std.mem.startsWith(u8, args[i], "-")) {
        id = args[i];
        i += 1;
    }
    while (i < args.len) {
        const flag = args[i];
        i += 1;
        if (std.mem.eql(u8, flag, "--status")) {
            if (i >= args.len or status != null) return .{ .err = .{ .invalid_loop_arguments = "--status requires one value" } };
            const value = args[i];
            i += 1;
            if (std.mem.eql(u8, value, "complete")) status = .complete else if (std.mem.eql(u8, value, "blocked")) status = .blocked else return .{ .err = .{ .invalid_loop_arguments = "status must be complete or blocked" } };
        } else if (std.mem.eql(u8, flag, "--summary")) {
            if (i >= args.len or summary != null) return .{ .err = .{ .invalid_loop_arguments = "--summary requires one value" } };
            summary = args[i];
            i += 1;
        } else return .{ .err = .{ .unknown_option = flag } };
    }
    if (status == null) return .{ .err = .{ .invalid_loop_arguments = "update requires --status" } };
    return .{ .ok = .{ .update = .{ .id = id, .status = status.?, .summary = summary } } };
}

fn parseVerify(args: []const []const u8) LoopCommandResult {
    var id: ?[]const u8 = null;
    var passed: ?bool = null;
    var reason: ?[]const u8 = null;
    var i: usize = 1;
    if (i < args.len and !std.mem.startsWith(u8, args[i], "-")) {
        id = args[i];
        i += 1;
    }
    while (i < args.len) {
        const flag = args[i];
        i += 1;
        if (std.mem.eql(u8, flag, "--pass") or std.mem.eql(u8, flag, "--fail")) {
            if (passed != null) return .{ .err = .{ .invalid_loop_arguments = "choose exactly one of --pass or --fail" } };
            passed = std.mem.eql(u8, flag, "--pass");
        } else if (std.mem.eql(u8, flag, "--reason")) {
            if (i >= args.len or reason != null) return .{ .err = .{ .invalid_loop_arguments = "--reason requires one value" } };
            reason = args[i];
            i += 1;
        } else return .{ .err = .{ .unknown_option = flag } };
    }
    if (passed == null or (passed.? and reason != null) or (!passed.? and reason == null)) return .{ .err = .{ .invalid_loop_arguments = "verify requires --pass or --fail --reason <text>" } };
    return .{ .ok = .{ .verify = .{ .id = id, .passed = passed.?, .reason = reason } } };
}

fn parseInteger(comptime T: type, value: []const u8) ?T {
    return std.fmt.parseInt(T, value, 10) catch null;
}
fn parseDuration(value: []const u8) ?u64 {
    if (value.len < 2) return null;
    const suffix = value[value.len - 1];
    const factor: u64 = switch (suffix) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        else => return null,
    };
    const n = parseInteger(u64, value[0 .. value.len - 1]) orelse return null;
    return std.math.mul(u64, n, factor) catch null;
}
fn extra(value: []const u8) LoopCommandResult {
    return .{ .err = .{ .extra_arguments = value } };
}

test "loop run parses backend, limits, prompt, and passthrough" {
    const r = parseLoopCommand(std.testing.allocator, &.{ "--backend=agy", "--verifier", "codex", "--model=x", "--yolo", "--max-turns=2", "--token-budget", "42", "--timeout=45m", "--json", "fix", "the bug", "--", "--danger", "x" }, true, "");
    const o = switch (r) {
        .ok => |c| c.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(o.prompt);
    try std.testing.expectEqual(BackendKind.agy, o.backend);
    try std.testing.expectEqual(@as(u32, 2), o.max_turns.?);
    try std.testing.expectEqual(@as(u64, 2700), o.timeout_seconds.?);
    try std.testing.expectEqualStrings("fix the bug", o.prompt);
    try std.testing.expectEqualStrings("--danger", o.extra_backend_args[0]);
}

test "loop run defaults to Codex and still rejects invalid backends and conflicting modes" {
    const default_result = parseLoopCommand(std.testing.allocator, &.{"fix"}, true, "");
    const default_options = switch (default_result) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(default_options.prompt);
    try std.testing.expectEqual(BackendKind.codex, default_options.backend);

    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "-b", "nope", "fix" }, true, "")) {
        .err => |e| e == .unknown_backend,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "-b", "codex", "--quiet", "--json", "fix" }, true, "")) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
}

test "loop run accepts piped prompt and parses duration suffixes" {
    const r = parseLoopCommand(std.testing.allocator, &.{ "-b", "droid", "--timeout", "8h" }, false, " piped prompt \n");
    const o = switch (r) {
        .ok => |c| c.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(o.prompt);
    try std.testing.expectEqual(@as(u64, 28800), o.timeout_seconds.?);
    try std.testing.expectEqualStrings("piped prompt", o.prompt);
}

test "loop run parses options around positional prompt and prompt file" {
    const parsed = parseLoopCommand(std.testing.allocator, &.{ "fix", "the", "build", "--max-turns", "5", "--quiet" }, true, "");
    const o = switch (parsed) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(o.prompt);
    try std.testing.expectEqualStrings("fix the build", o.prompt);
    try std.testing.expectEqual(@as(u32, 5), o.max_turns.?);
    try std.testing.expectEqual(OutputMode.quiet, o.output_mode);

    const file = parseLoopCommand(std.testing.allocator, &.{ "--prompt-file=task.md", "--yolo" }, true, "");
    const file_options = switch (file) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    try std.testing.expectEqualStrings("task.md", file_options.prompt_file.?);
    try std.testing.expect(file_options.yolo);
    try std.testing.expectEqualStrings("", file_options.prompt);
    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "text", "--prompt-file", "task.md" }, true, "")) {
        .err => true,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "text", "--misspelled" }, true, "")) {
        .err => |e| e == .unknown_option,
        else => false,
    });
    const literal = parseLoopCommand(std.testing.allocator, &.{"@task.md"}, true, "");
    const literal_options = switch (literal) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(literal_options.prompt);
    try std.testing.expectEqualStrings("@task.md", literal_options.prompt);
}

test "loop subcommands validate update and verify combinations" {
    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "update", "--status", "blocked" }, true, "")) {
        .ok => |c| c == .update,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "verify", "--pass", "--fail" }, true, "")) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(std.testing.allocator, &.{ "verify", "--fail", "--reason", "bad" }, true, "")) {
        .ok => |c| c == .verify,
        else => false,
    });
}

test "backend binary is one argument in both option forms" {
    for ([_][]const []const u8{ &.{ "task", "--backend-bin", "/tool with spaces" }, &.{ "--backend-bin=/tool with spaces", "task" } }) |args| {
        const parsed = parseLoopCommand(std.testing.allocator, args, true, "");
        const run_options = parsed.ok.run;
        defer std.testing.allocator.free(run_options.prompt);
        try std.testing.expectEqualStrings("/tool with spaces", run_options.backend_bin.?);
    }
    try std.testing.expect(parseLoopCommand(std.testing.allocator, &.{"--backend-bin="}, true, "") == .err);
    try std.testing.expect(parseLoopCommand(std.testing.allocator, &.{"--backend-bin"}, true, "") == .err);
}

test "verifier CLI arguments remain isolated and preserve native-default selections" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(a, &.{ "task", "--verifier-model=", "--verifier-bin=", "--verifier-arg=--example", "--verifier-arg", "literal value", "--", "--worker-only" }, true, "");
    const run_options = parsed.ok.run;
    defer deinitParsedRun(a, run_options);
    try std.testing.expect(run_options.verifier_options.model_explicit);
    try std.testing.expect(run_options.verifier_options.model == null);
    try std.testing.expect(run_options.verifier_options.backend_bin_explicit);
    try std.testing.expect(run_options.verifier_options.backend_bin == null);
    try std.testing.expectEqual(@as(usize, 2), run_options.verifier_options.args.len);
    try std.testing.expectEqualStrings("--example", run_options.verifier_options.args[0]);
    try std.testing.expectEqualStrings("literal value", run_options.verifier_options.args[1]);
    try std.testing.expectEqualStrings("--worker-only", run_options.extra_backend_args[0]);
    for ([_][]const u8{ "--verifier=agy", "--verifier-model=m", "--verifier-bin=tool", "--verifier-arg=--foo" }) |flag| {
        try std.testing.expect(parseLoopCommand(a, &.{ "task", "--no-verify", flag }, true, "") == .err);
    }
}

test "verifier argument allocation cleans success and every parser failure" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |malformed| {
        var completed = false;
        for (0..32) |fail_index| {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
            const args: []const []const u8 = if (malformed) &.{ "--verifier-arg=a", "--verifier-arg=b", "--unknown" } else &.{ "task", "words", "--verifier-arg=a", "--verifier-arg=b" };
            const parsed = parseLoopCommand(failing.allocator(), args, true, "");
            switch (parsed) {
                .ok => |command| deinitParsedRun(failing.allocator(), command.run),
                .err => {},
            }
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (!failing.has_induced_failure) {
                completed = true;
                break;
            }
        }
        try std.testing.expect(completed);
    }
}

test "run and resume parse explicit sandbox without approval bypass" {
    for (std.meta.tags(SandboxPolicy)) |policy| {
        const flag = try std.fmt.allocPrint(std.testing.allocator, "--sandbox={s}", .{@tagName(policy)});
        defer std.testing.allocator.free(flag);
        const parsed = parseLoopCommand(std.testing.allocator, &.{ "task", flag }, true, "");
        try std.testing.expect(parsed == .ok);
        defer deinitParsedRun(std.testing.allocator, parsed.ok.run);
        try std.testing.expectEqual(policy, parsed.ok.run.sandbox.?);
        try std.testing.expect(!parsed.ok.run.yolo);
        const resumed = parseLoopCommand(std.testing.allocator, &.{ "resume", "--last", "--sandbox", @tagName(policy) }, true, "");
        try std.testing.expect(resumed == .ok);
        try std.testing.expectEqual(policy, resumed.ok.@"resume".sandbox.?);
        try std.testing.expect(!resumed.ok.@"resume".yolo);
    }
    const yolo = parseLoopCommand(std.testing.allocator, &.{ "resume", "saved-id", "--yolo" }, true, "");
    try std.testing.expect(yolo.ok.@"resume".yolo);
    try std.testing.expect(yolo.ok.@"resume".sandbox == null);
    for ([_][]const []const u8{
        &.{ "task", "--sandbox=workspace-write", "--yolo" },
        &.{ "--yolo", "--sandbox", "read-only", "task" },
        &.{ "resume", "--sandbox=backend-default", "--yolo" },
        &.{ "resume", "--yolo", "--sandbox", "danger-full-access" },
        &.{ "--sandbox=1", "task" },
        &.{ "--sandbox", "full", "task" },
        &.{ "resume", "--sandbox" },
        &.{ "resume", "--sandbox=" },
    }) |args| try std.testing.expect(parseLoopCommand(std.testing.allocator, args, true, "") == .err);
}

test "resume accepts only presence-aware execution overrides" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(a, &.{ "resume", "--last", "--objective", "repair", "--env", "JAVA_HOME=/jdk=a", "--env=EMPTY=", "--env-file", "one.env", "--env-file=two.env", "--path-prepend", "bin1", "--path-prepend=bin2", "--backend-bin=./worker", "--verifier-bin=", "--model=", "--verifier-model=check", "--reasoning-effort=high", "--verifier-reasoning-effort=", "--log-dir=logs" }, true, "");
    try std.testing.expect(parsed == .ok);
    const value = parsed.ok.@"resume";
    defer deinitParsedResume(a, value);
    try std.testing.expect(value.last);
    try std.testing.expectEqualStrings("repair", value.objective.?);
    try std.testing.expectEqualStrings("/jdk=a", value.env[0].value);
    try std.testing.expectEqualStrings("", value.env[1].value);
    try std.testing.expectEqual(@as(usize, 2), value.env_files.len);
    try std.testing.expectEqual(@as(usize, 2), value.path_prepend.len);
    try std.testing.expect(value.path_prepend_explicit);
    try std.testing.expectEqualStrings("./worker", value.backend_bin.?);
    try std.testing.expect(value.verifier_bin_explicit and value.verifier_bin == null);
    try std.testing.expect(value.model_explicit and value.model == null);
    try std.testing.expectEqualStrings("check", value.verifier_model.?);
    try std.testing.expectEqualStrings("high", value.reasoning_effort.?);
    try std.testing.expect(value.verifier_reasoning_explicit and value.verifier_reasoning_effort == null);
    try std.testing.expectEqualStrings("logs", value.log_dir.?);
    for ([_][]const u8{ "--config=x", "--prompt-file=x", "--backend=agy", "--verifier=droid", "--max-turns=2", "--token-budget=2", "new prompt" }) |flag| {
        try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", flag }, true, "") == .err);
    }
    try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", "--env=MATCHA_LOOP_ID=other" }, true, "") == .err);
    try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", "--env=BAD-NAME=value" }, true, "") == .err);
    try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", "--env" }, true, "") == .err);
    try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", "--last" }, true, "") == .err);
}

test "resume parser frees partial override arrays on allocation failure" {
    const a = std.testing.allocator;
    var completed = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const parsed = parseLoopCommand(failing.allocator(), &.{ "resume", "id", "--env=A=1", "--env=B=2", "--env-file=one", "--path-prepend=bin" }, true, "");
        switch (parsed) {
            .ok => |command| deinitParsedResume(failing.allocator(), command.@"resume"),
            .err => {},
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) {
            completed = true;
            break;
        }
    }
    try std.testing.expect(completed);
}

test "run parser accepts repeatable environment and reasoning settings" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(a, &.{ "task", "--env=A=first", "--env=A=second", "--env-file=one.env", "--path-prepend=bin-one", "--path-prepend=bin-two", "--reasoning-effort=high", "--verifier-reasoning-effort=medium" }, true, "");
    try std.testing.expect(parsed == .ok);
    const run_options = parsed.ok.run;
    defer deinitParsedRun(a, run_options);
    try std.testing.expectEqual(@as(usize, 2), run_options.env.len);
    try std.testing.expectEqualStrings("second", run_options.env[1].value);
    try std.testing.expectEqualStrings("one.env", run_options.env_files[0]);
    try std.testing.expectEqualStrings("bin-two", run_options.path_prepend[1]);
    try std.testing.expectEqualStrings("high", run_options.reasoning_effort.?);
    try std.testing.expectEqualStrings("medium", run_options.verifier_options.reasoning_effort.?);
}
