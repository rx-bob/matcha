const std = @import("std");
const errors = @import("../errors.zig");
const etiquette = @import("../etiquette/etiquette.zig");

pub const BackendKind = enum { codex, droid, agy };
pub const SandboxPolicy = enum {
    @"read-only",
    @"workspace-write",
    @"danger-full-access",
    @"backend-default",
};
pub const OutputMode = enum { live, quiet, json };
pub const ContextMode = enum { @"continue", fresh };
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
    etiquette_reminder_every: u32 = etiquette.default_reminder_every,
    context_mode: ContextMode = .@"continue",
    context_mode_explicit: bool = false,
    compact_threshold_pct: ?u8 = null,
    compact_threshold_explicit: bool = false,
    context_window: ?u64 = null,
    context_window_explicit: bool = false,
    turn_timeout_seconds: ?u64 = null,
    turn_timeout_explicit: bool = false,
    skip_tui: bool = false,
};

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
    policy_explicit: bool = false,
    log_dir_explicit: bool = false,
    env_replace: bool = false,
    verifier_backend: ?BackendKind = null,
    verifier_backend_explicit: bool = false,
    verifier_settings: ?VerifierOptions = null,
    configure: bool = false,
    context_mode: ?ContextMode = null,
    compact_threshold_pct: ?u8 = null,
    compact_threshold_explicit: bool = false,
    turn_timeout_seconds: ?u64 = null,
    turn_timeout_explicit: bool = false,
    context_window: ?u64 = null,
    context_window_explicit: bool = false,
};

pub fn deinitParsedResume(allocator: std.mem.Allocator, parsed: ResumeOptions) void {
    allocator.free(parsed.env);
    allocator.free(parsed.env_files);
    allocator.free(parsed.path_prepend);
}
pub const ShowOptions = struct { id: ?[]const u8 = null };
pub const UpdateOptions = struct {
    id: ?[]const u8 = null,
    status: LoopStatus,
    summary: ?[]const u8 = null,
};
pub const VerifyOptions = struct {
    id: ?[]const u8 = null,
    passed: bool,
    reason: ?[]const u8 = null,
};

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

const sandbox_usage = "--sandbox requires one of read-only, workspace-write, " ++
    "danger-full-access, or backend-default";
const env_requirement = "--env requires KEY=VALUE with a valid name";
const context_mode_usage = "--context-mode requires continue or fresh";
const compact_threshold_usage = "--compact-threshold requires a percentage from 1 to 100, " ++
    "optionally suffixed with %, or off/none to clear";
const context_window_usage = "--context-window requires a positive token count";

fn commandFailure(err: errors.CliError) LoopCommandResult {
    return .{ .err = err };
}

fn argFailure(err: errors.CliError) ArgumentResult {
    return .{ .result = .{ .err = err } };
}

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
    const names = [_][]const u8{
        "resume",
        "list",
        "show",
        "update",
        "verify",
        "config",
        "help",
        "--help",
        "-h",
    };
    for (names) |name| if (std.mem.eql(u8, arg, name)) return true;
    std.debug.assert(names.len == 9);
    return false;
}

fn parseBackend(value: []const u8) ?BackendKind {
    if (std.mem.eql(u8, value, "codex")) return .codex;
    if (std.mem.eql(u8, value, "droid")) return .droid;
    if (std.mem.eql(u8, value, "agy")) return .agy;
    return null;
}

pub fn parseContextMode(value: []const u8) ?ContextMode {
    if (std.mem.eql(u8, value, "continue")) return .@"continue";
    if (std.mem.eql(u8, value, "fresh")) return .fresh;
    return null;
}

pub fn validCompactThreshold(percent: u8) bool {
    return percent >= 1 and percent <= 100;
}

pub fn parseCompactPercent(value: []const u8) ?u8 {
    if (value.len == 0) return null;
    const digits = if (value[value.len - 1] == '%') value[0 .. value.len - 1] else value;
    std.debug.assert(digits.len <= value.len);
    if (digits.len == 0) return null;
    const percent = parseInteger(u8, digits) orelse return null;
    if (!validCompactThreshold(percent)) return null;
    std.debug.assert(validCompactThreshold(percent));
    return percent;
}

fn isCompactClear(value: []const u8) bool {
    return std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "none");
}

fn isTimeoutClear(value: []const u8) bool {
    return std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "unlimited");
}

fn parseRun(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdin_is_tty: bool,
    stdin_bytes: []const u8,
) LoopCommandResult {
    var parser = RunParser.init(allocator, args, stdin_is_tty, stdin_bytes);
    defer parser.deinit();
    return parser.parse();
}

const ArgumentResult = union(enum) {
    handled,
    unmatched,
    result: LoopCommandResult,
};

const RunParser = struct {
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdin_is_tty: bool,
    stdin_bytes: []const u8,
    backend: BackendKind = .codex,
    backend_explicit: bool = false,
    backend_bin: ?[]const u8 = null,
    verifier: ?BackendKind = null,
    verifier_options: VerifierOptions = .{},
    verifier_args: std.ArrayList([]const u8) = .empty,
    env_entries: std.ArrayList(EnvEntry) = .empty,
    env_files: std.ArrayList([]const u8) = .empty,
    path_entries: std.ArrayList([]const u8) = .empty,
    path_prepend_explicit: bool = false,
    no_verify: bool = false,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    yolo: bool = false,
    sandbox: ?SandboxPolicy = null,
    max_turns: ?u32 = null,
    turn_limit_explicit: bool = false,
    token_budget: ?u64 = null,
    timeout_seconds: ?u64 = null,
    context_mode: ContextMode = .@"continue",
    context_mode_explicit: bool = false,
    explicit_continue: bool = false,
    fresh_context_flag: bool = false,
    compact_threshold_pct: ?u8 = null,
    compact_threshold_explicit: bool = false,
    context_window: ?u64 = null,
    context_window_explicit: bool = false,
    turn_timeout_seconds: ?u64 = null,
    turn_timeout_explicit: bool = false,
    skip_tui: bool = false,
    output_mode: OutputMode = .live,
    quiet_set: bool = false,
    json_set: bool = false,
    prompt_parts: std.ArrayList([]const u8) = .empty,
    positional: bool = false,
    prompt_file: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    log_dir: ?[]const u8 = null,
    extra_args_explicit: bool = false,
    extra_args: []const []const u8 = &.{},
    prompt: []const u8 = "",
    prompt_owned: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        args: []const []const u8,
        stdin_is_tty: bool,
        stdin_bytes: []const u8,
    ) RunParser {
        return .{
            .allocator = allocator,
            .args = args,
            .stdin_is_tty = stdin_is_tty,
            .stdin_bytes = stdin_bytes,
        };
    }

    fn deinit(self: *RunParser) void {
        self.verifier_args.deinit(self.allocator);
        self.env_entries.deinit(self.allocator);
        self.env_files.deinit(self.allocator);
        self.path_entries.deinit(self.allocator);
        self.prompt_parts.deinit(self.allocator);
        if (self.prompt_owned) self.allocator.free(self.prompt);
    }

    fn parse(self: *RunParser) LoopCommandResult {
        var i: usize = 0;
        while (i < self.args.len) : (i += 1) {
            const arg = self.args[i];
            std.debug.assert(i < self.args.len);
            if (i + 1 == self.args.len and needsValue(arg)) {
                return commandFailure(.{ .missing_value = arg });
            }
            if (std.mem.eql(u8, arg, "--")) {
                self.extra_args_explicit = true;
                self.extra_args = self.args[i + 1 ..];
                std.debug.assert(i + 1 <= self.args.len);
                break;
            }
            switch (self.parseValueArgument(&i)) {
                .handled => continue,
                .result => |result| return result,
                .unmatched => {},
            }
            switch (self.parseCoreArgument(&i)) {
                .handled => continue,
                .result => |result| return result,
                .unmatched => {},
            }
            switch (self.parseLimitArgument(&i)) {
                .handled => continue,
                .result => |result| return result,
                .unmatched => {},
            }
            self.positional = true;
            self.prompt_parts.append(self.allocator, arg) catch return outOfMemory();
        }
        std.debug.assert(self.prompt_parts.items.len <= self.args.len);
        std.debug.assert(self.extra_args.len <= self.args.len);
        return self.finish();
    }

    fn parseValueArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const args = self.args;
        const arg = args[index.*];
        if (optionValue(args, index, "--env")) |value| {
            const entry = parseEnvAssignment(value) orelse
                return argFailure(.{ .invalid_loop_arguments = env_requirement });
            self.env_entries.append(self.allocator, entry) catch
                return argFailure(.{ .invalid_loop_arguments = "out of memory" });
        } else if (optionValue(args, index, "--env-file")) |value| {
            if (value.len == 0) return argFailure(.{ .missing_value = "--env-file" });
            self.env_files.append(self.allocator, value) catch
                return argFailure(.{ .invalid_loop_arguments = "out of memory" });
            std.debug.assert(self.env_files.items.len >= 1);
        } else if (optionValue(args, index, "--path-prepend")) |value| {
            if (value.len == 0) return argFailure(.{ .missing_value = "--path-prepend" });
            self.path_prepend_explicit = true;
            std.debug.assert(self.path_prepend_explicit);
            self.path_entries.append(self.allocator, value) catch
                return argFailure(.{ .invalid_loop_arguments = "out of memory" });
        } else if (optionValue(args, index, "--reasoning-effort")) |value| {
            if (value.len == 0) {
                return argFailure(.{ .missing_value = "--reasoning-effort" });
            }
            self.reasoning_effort = value;
            std.debug.assert(self.reasoning_effort.?.len > 0);
        } else if (optionValue(args, index, "--verifier-reasoning-effort")) |value| {
            self.verifier_options.reasoning_explicit = true;
            self.verifier_options.reasoning_effort = if (value.len == 0) null else value;
        } else if (optionValue(args, index, "--verifier-model")) |value| {
            self.verifier_options.model_explicit = true;
            self.verifier_options.model = if (value.len == 0) null else value;
        } else if (optionValue(args, index, "--verifier-bin")) |value| {
            self.verifier_options.backend_bin_explicit = true;
            self.verifier_options.backend_bin = if (value.len == 0) null else value;
        } else if (std.mem.eql(u8, arg, "--verifier-arg") or
            std.mem.startsWith(u8, arg, "--verifier-arg="))
        {
            const inline_prefix = "--verifier-arg=";
            const value = if (std.mem.startsWith(u8, arg, inline_prefix))
                arg[inline_prefix.len..]
            else blk: {
                index.* += 1;
                break :blk if (index.* < args.len)
                    args[index.*]
                else
                    return argFailure(.{ .missing_value = arg });
            };
            self.verifier_options.args_explicit = true;
            self.verifier_args.append(self.allocator, value) catch
                return argFailure(.{ .invalid_loop_arguments = "out of memory" });
            std.debug.assert(self.verifier_options.args_explicit);
        } else return .unmatched;
        std.debug.assert(index.* <= args.len);
        return .handled;
    }

    fn parseCoreArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const file_result = self.parseFileArgument(index);
        switch (file_result) {
            .unmatched => {},
            else => return file_result,
        }
        const backend_result = self.parseBackendArgument(index);
        std.debug.assert(index.* <= self.args.len);
        return backend_result;
    }

    fn parseFileArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const args = self.args;
        const arg = args[index.*];
        if (std.mem.eql(u8, arg, "--backend-bin")) {
            index.* += 1;
            self.backend_bin = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            if (self.backend_bin.?.len == 0) {
                return argFailure(.{ .missing_value = arg });
            }
            std.debug.assert(self.backend_bin.?.len > 0);
        } else if (std.mem.startsWith(u8, arg, "--backend-bin=")) {
            self.backend_bin = arg["--backend-bin=".len..];
            if (self.backend_bin.?.len == 0) {
                return argFailure(.{ .missing_value = "--backend-bin" });
            }
            std.debug.assert(self.backend_bin.?.len > 0);
        } else if (std.mem.eql(u8, arg, "--config")) {
            index.* += 1;
            self.config_path = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            std.debug.assert(self.config_path != null);
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            self.config_path = arg["--config=".len..];
            if (self.config_path.?.len == 0) {
                return argFailure(.{ .missing_value = "--config" });
            }
        } else if (std.mem.eql(u8, arg, "--log-dir")) {
            index.* += 1;
            self.log_dir = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            std.debug.assert(self.log_dir != null);
        } else if (std.mem.startsWith(u8, arg, "--log-dir=")) {
            self.log_dir = arg["--log-dir=".len..];
            if (self.log_dir.?.len == 0) {
                return argFailure(.{ .missing_value = "--log-dir" });
            }
        } else if (std.mem.eql(u8, arg, "--prompt-file")) {
            index.* += 1;
            self.prompt_file = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            std.debug.assert(self.prompt_file != null);
        } else if (std.mem.startsWith(u8, arg, "--prompt-file=")) {
            self.prompt_file = arg["--prompt-file=".len..];
            if (self.prompt_file.?.len == 0) {
                return argFailure(.{ .missing_value = "--prompt-file" });
            }
        } else return .unmatched;
        std.debug.assert(index.* <= args.len);
        return .handled;
    }

    fn parseBackendArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const args = self.args;
        const arg = args[index.*];
        if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--backend")) {
            index.* += 1;
            const value = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            self.backend = parseBackend(value) orelse
                return argFailure(.{ .unknown_backend = value });
            self.backend_explicit = true;
            std.debug.assert(self.backend_explicit);
        } else if (std.mem.startsWith(u8, arg, "--backend=")) {
            const value = arg["--backend=".len..];
            self.backend = parseBackend(value) orelse
                return argFailure(.{ .unknown_backend = value });
            self.backend_explicit = true;
            std.debug.assert(self.backend_explicit);
        } else if (std.mem.eql(u8, arg, "--verifier")) {
            index.* += 1;
            const value = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            self.verifier = parseBackend(value) orelse
                return argFailure(.{ .unknown_backend = value });
            std.debug.assert(self.verifier != null);
        } else if (std.mem.startsWith(u8, arg, "--verifier=")) {
            const value = arg["--verifier=".len..];
            self.verifier = parseBackend(value) orelse
                return argFailure(.{ .unknown_backend = value });
            std.debug.assert(self.verifier != null);
        } else if (std.mem.eql(u8, arg, "--no-verify")) {
            self.no_verify = true;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--model")) {
            index.* += 1;
            self.model = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            std.debug.assert(self.model != null);
        } else if (std.mem.startsWith(u8, arg, "--model=")) {
            self.model = arg["--model=".len..];
        } else return .unmatched;
        std.debug.assert(index.* <= args.len);
        return .handled;
    }

    fn parseLimitArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const context_result = self.parseContextArgument(index);
        switch (context_result) {
            .unmatched => {},
            else => return context_result,
        }
        const policy_result = self.parsePolicyArgument(index);
        switch (policy_result) {
            .unmatched => {},
            else => return policy_result,
        }
        return self.parseBudgetArgument(index);
    }

    fn parseContextArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const args = self.args;
        const arg = args[index.*];
        if (optionValue(args, index, "--context-mode")) |value| {
            self.context_mode = parseContextMode(value) orelse
                return argFailure(.{ .invalid_loop_arguments = context_mode_usage });
            self.context_mode_explicit = true;
            self.explicit_continue = self.context_mode == .@"continue";
            std.debug.assert(self.context_mode_explicit);
        } else if (std.mem.eql(u8, arg, "--fresh-context")) {
            self.context_mode = .fresh;
            self.context_mode_explicit = true;
            self.fresh_context_flag = true;
            std.debug.assert(self.context_mode == .fresh);
        } else if (optionValue(args, index, "--compact-threshold")) |value| {
            if (isCompactClear(value)) {
                self.compact_threshold_pct = null;
            } else {
                self.compact_threshold_pct = parseCompactPercent(value) orelse
                    return argFailure(.{ .invalid_loop_arguments = compact_threshold_usage });
            }
            self.compact_threshold_explicit = true;
            std.debug.assert(self.compact_threshold_explicit);
        } else if (optionValue(args, index, "--turn-timeout")) |value| {
            if (isTimeoutClear(value)) {
                self.turn_timeout_seconds = null;
            } else {
                const seconds = parseDuration(value) orelse
                    return argFailure(.{ .invalid_duration = value });
                if (seconds == 0) return argFailure(.{ .invalid_duration = value });
                self.turn_timeout_seconds = seconds;
                std.debug.assert(self.turn_timeout_seconds.? > 0);
            }
            self.turn_timeout_explicit = true;
            std.debug.assert(self.turn_timeout_explicit);
        } else if (optionValue(args, index, "--context-window")) |value| {
            const tokens = parseInteger(u64, value) orelse
                return argFailure(.{ .invalid_loop_arguments = context_window_usage });
            if (tokens == 0) {
                return argFailure(.{ .invalid_loop_arguments = context_window_usage });
            }
            self.context_window = tokens;
            self.context_window_explicit = true;
            std.debug.assert(self.context_window.? > 0);
        } else if (std.mem.eql(u8, arg, "-y") or std.mem.eql(u8, arg, "--yes")) {
            self.skip_tui = true;
            std.debug.assert(self.skip_tui);
        } else return .unmatched;
        std.debug.assert(index.* <= args.len);
        return .handled;
    }

    fn parsePolicyArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const args = self.args;
        const arg = args[index.*];
        if (std.mem.eql(u8, arg, "--sandbox")) {
            index.* += 1;
            if (index.* >= args.len) {
                return argFailure(.{ .missing_value = "--sandbox" });
            }
            self.sandbox = std.meta.stringToEnum(SandboxPolicy, args[index.*]) orelse
                return argFailure(.{ .invalid_loop_arguments = sandbox_usage });
            std.debug.assert(self.sandbox != null);
        } else if (std.mem.startsWith(u8, arg, "--sandbox=")) {
            const value = arg["--sandbox=".len..];
            self.sandbox = std.meta.stringToEnum(SandboxPolicy, value) orelse
                return argFailure(.{ .invalid_loop_arguments = sandbox_usage });
            std.debug.assert(self.sandbox != null);
        } else if (std.mem.eql(u8, arg, "--yolo")) {
            self.yolo = true;
        } else return .unmatched;
        std.debug.assert(index.* <= args.len);
        return .handled;
    }

    fn parseBudgetArgument(self: *RunParser, index: *usize) ArgumentResult {
        std.debug.assert(index.* < self.args.len);
        const args = self.args;
        const arg = args[index.*];
        if (std.mem.eql(u8, arg, "--max-turns")) {
            index.* += 1;
            const value = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            self.max_turns = parseInteger(u32, value) orelse
                return argFailure(.{ .invalid_number = value });
            self.turn_limit_explicit = true;
            std.debug.assert(self.turn_limit_explicit);
        } else if (std.mem.startsWith(u8, arg, "--max-turns=")) {
            const value = arg["--max-turns=".len..];
            self.max_turns = parseInteger(u32, value) orelse
                return argFailure(.{ .invalid_number = value });
            self.turn_limit_explicit = true;
            std.debug.assert(self.turn_limit_explicit);
        } else if (std.mem.eql(u8, arg, "--unlimited")) {
            self.max_turns = null;
            self.turn_limit_explicit = true;
        } else if (std.mem.eql(u8, arg, "--token-budget")) {
            index.* += 1;
            const value = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            self.token_budget = parseInteger(u64, value) orelse
                return argFailure(.{ .invalid_number = value });
            std.debug.assert(self.token_budget != null);
        } else if (std.mem.startsWith(u8, arg, "--token-budget=")) {
            const value = arg["--token-budget=".len..];
            self.token_budget = parseInteger(u64, value) orelse
                return argFailure(.{ .invalid_number = value });
            std.debug.assert(self.token_budget != null);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            index.* += 1;
            const value = if (index.* < args.len)
                args[index.*]
            else
                return argFailure(.{ .missing_value = arg });
            self.timeout_seconds = parseDuration(value) orelse
                return argFailure(.{ .invalid_duration = value });
            std.debug.assert(self.timeout_seconds != null);
        } else if (std.mem.startsWith(u8, arg, "--timeout=")) {
            const value = arg["--timeout=".len..];
            self.timeout_seconds = parseDuration(value) orelse
                return argFailure(.{ .invalid_duration = value });
            std.debug.assert(self.timeout_seconds != null);
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            self.output_mode = .quiet;
            self.quiet_set = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            self.output_mode = .json;
            self.json_set = true;
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            return argFailure(.{ .unknown_option = arg });
        } else return .unmatched;
        std.debug.assert(index.* <= args.len);
        return .handled;
    }

    fn finish(self: *RunParser) LoopCommandResult {
        std.debug.assert(self.prompt.len == 0 or self.prompt_owned);
        std.debug.assert(self.extra_args.len == 0 or self.extra_args_explicit);
        if (self.sandbox != null and self.yolo) {
            return commandFailure(.{
                .invalid_loop_arguments = "--sandbox cannot be combined with --yolo",
            });
        }
        const verifier_configured = self.verifier != null or
            self.verifier_options.model_explicit or
            self.verifier_options.backend_bin_explicit or
            self.verifier_options.reasoning_explicit or
            self.verifier_options.args_explicit;
        if (self.no_verify and verifier_configured) {
            return commandFailure(.{
                .invalid_loop_arguments = "verifier options cannot be combined with --no-verify",
            });
        }
        if (self.quiet_set and self.json_set) {
            return commandFailure(.{
                .invalid_loop_arguments = "--quiet cannot be combined with --json",
            });
        }
        if (self.prompt_parts.items.len > 0 and self.prompt_file != null) {
            return commandFailure(.{
                .invalid_loop_arguments = "positional prompt and --prompt-file cannot be combined",
            });
        }
        if (self.fresh_context_flag and self.explicit_continue) {
            return commandFailure(.{
                .invalid_loop_arguments = "--fresh-context cannot be combined with " ++
                    "--context-mode continue",
            });
        }
        if (self.context_mode == .fresh and
            self.compact_threshold_explicit and
            self.compact_threshold_pct != null)
        {
            return commandFailure(.{
                .invalid_loop_arguments = "--compact-threshold cannot be combined with " ++
                    "fresh context mode",
            });
        }
        std.debug.assert(self.output_mode != .quiet or self.quiet_set);
        if (self.buildPrompt()) |result| return result;
        return self.intoResult();
    }

    fn buildPrompt(self: *RunParser) ?LoopCommandResult {
        std.debug.assert(self.prompt_parts.items.len == 0 or self.prompt_file == null);
        if (self.prompt_parts.items.len > 0) {
            self.prompt = std.mem.join(
                self.allocator,
                " ",
                self.prompt_parts.items,
            ) catch return commandFailure(.{
                .invalid_loop_arguments = "out of memory",
            });
            self.prompt_owned = true;
        } else if (self.prompt_file == null and
            !self.stdin_is_tty and
            self.stdin_bytes.len > 0)
        {
            const trimmed = std.mem.trim(u8, self.stdin_bytes, " \t\r\n");
            if (trimmed.len == 0) return .{ .err = .missing_prompt };
            self.prompt = self.allocator.dupe(u8, trimmed) catch
                return commandFailure(.{ .invalid_loop_arguments = "out of memory" });
            self.prompt_owned = true;
        }
        std.debug.assert(self.prompt.len == 0 or self.prompt_owned);
        std.debug.assert(!self.prompt_owned or self.prompt.len > 0);
        return null;
    }

    fn intoResult(self: *RunParser) LoopCommandResult {
        std.debug.assert(self.verifier_args.items.len == 0 or self.verifier_options.args_explicit);
        std.debug.assert(self.backend_explicit or self.backend == .codex);
        const allocator = self.allocator;
        self.verifier_options.args = self.verifier_args.toOwnedSlice(allocator) catch
            return outOfMemory();
        std.debug.assert(self.verifier_args.items.len == 0);
        const owned_env = self.env_entries.toOwnedSlice(allocator) catch {
            allocator.free(self.verifier_options.args);
            return outOfMemory();
        };
        std.debug.assert(self.env_entries.items.len == 0);
        const owned_files = self.env_files.toOwnedSlice(allocator) catch {
            allocator.free(self.verifier_options.args);
            allocator.free(owned_env);
            return outOfMemory();
        };
        std.debug.assert(self.env_files.items.len == 0);
        const owned_paths = self.path_entries.toOwnedSlice(allocator) catch {
            allocator.free(self.verifier_options.args);
            allocator.free(owned_env);
            allocator.free(owned_files);
            return outOfMemory();
        };
        std.debug.assert(self.path_entries.items.len == 0);
        self.prompt_owned = false;
        return .{ .ok = .{ .run = .{
            .backend = self.backend,
            .backend_explicit = self.backend_explicit,
            .backend_bin = self.backend_bin,
            .verifier = self.verifier,
            .verifier_explicit = self.verifier != null,
            .verifier_options = self.verifier_options,
            .verify_enabled = !self.no_verify,
            .model = self.model,
            .reasoning_effort = self.reasoning_effort,
            .env = owned_env,
            .env_files = owned_files,
            .path_prepend = owned_paths,
            .path_prepend_explicit = self.path_prepend_explicit,
            .yolo = self.yolo,
            .sandbox = self.sandbox,
            .max_turns = self.max_turns,
            .turn_limit_explicit = self.turn_limit_explicit,
            .token_budget = self.token_budget,
            .timeout_seconds = self.timeout_seconds,
            .output_mode = self.output_mode,
            .prompt = self.prompt,
            .prompt_explicit = self.positional,
            .extra_args_explicit = self.extra_args_explicit,
            .prompt_file = self.prompt_file,
            .config_path = self.config_path,
            .log_dir = self.log_dir,
            .extra_backend_args = self.extra_args,
            .context_mode = self.context_mode,
            .context_mode_explicit = self.context_mode_explicit,
            .compact_threshold_pct = self.compact_threshold_pct,
            .compact_threshold_explicit = self.compact_threshold_explicit,
            .context_window = self.context_window,
            .context_window_explicit = self.context_window_explicit,
            .turn_timeout_seconds = self.turn_timeout_seconds,
            .turn_timeout_explicit = self.turn_timeout_explicit,
            .skip_tui = self.skip_tui,
        } } };
    }
};

fn parseSubcommand(allocator: std.mem.Allocator, args: []const []const u8) LoopCommandResult {
    std.debug.assert(args.len > 0);
    std.debug.assert(isReserved(args[0]));
    const cmd = args[0];
    std.debug.assert(cmd.len > 0);
    const is_help = std.mem.eql(u8, cmd, "help") or
        std.mem.eql(u8, cmd, "--help") or
        std.mem.eql(u8, cmd, "-h");
    if (is_help) {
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
        if (args.len > 2 or (args.len == 2 and std.mem.startsWith(u8, args[1], "-"))) {
            return commandFailure(.{
                .invalid_loop_arguments = "show accepts at most one loop id",
            });
        }
        return .{ .ok = .{ .show = .{ .id = if (args.len == 2) args[1] else null } } };
    }
    if (std.mem.eql(u8, cmd, "resume")) return parseResume(allocator, args);
    if (std.mem.eql(u8, cmd, "update")) return parseUpdate(args);
    return parseVerify(args);
}

fn parseResume(allocator: std.mem.Allocator, args: []const []const u8) LoopCommandResult {
    std.debug.assert(args.len > 0);
    std.debug.assert(std.mem.eql(u8, args[0], "resume"));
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
        if (o.id != null) {
            return commandFailure(.{
                .invalid_loop_arguments = "resume accepts id or --last",
            });
        }
        o.last = true;
        i += 1;
    }
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i + 1 == args.len and needsValue(arg)) {
            return commandFailure(.{ .missing_value = arg });
        }
        if (applyResumeOption(allocator, args, &i, &o, &env_entries, &env_files, &paths)) |result| {
            return result;
        }
        std.debug.assert(i < args.len);
    }
    std.debug.assert(i == args.len);
    std.debug.assert(env_entries.items.len <= args.len);
    if (o.sandbox != null and o.yolo) {
        return commandFailure(.{
            .invalid_loop_arguments = "--sandbox cannot be combined with --yolo",
        });
    }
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

fn applyResumeOption(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    i: *usize,
    o: *ResumeOptions,
    env_entries: *std.ArrayList(EnvEntry),
    env_files: *std.ArrayList([]const u8),
    paths: *std.ArrayList([]const u8),
) ?LoopCommandResult {
    std.debug.assert(i.* < args.len);
    const arg = args[i.*];
    if (optionValue(args, i, "--env")) |value| {
        const entry = parseEnvAssignment(value) orelse
            return commandFailure(.{ .invalid_loop_arguments = env_requirement });
        env_entries.append(allocator, entry) catch return outOfMemory();
    } else if (optionValue(args, i, "--env-file")) |value| {
        if (value.len == 0) return .{ .err = .{ .missing_value = "--env-file" } };
        env_files.append(allocator, value) catch return outOfMemory();
    } else if (optionValue(args, i, "--path-prepend")) |value| {
        if (value.len == 0) return .{ .err = .{ .missing_value = "--path-prepend" } };
        o.path_prepend_explicit = true;
        paths.append(allocator, value) catch return outOfMemory();
    } else if (optionValue(args, i, "--backend-bin")) |value| {
        if (value.len == 0) return .{ .err = .{ .missing_value = "--backend-bin" } };
        o.backend_bin = value;
    } else if (optionValue(args, i, "--verifier-bin")) |value| {
        o.verifier_bin_explicit = true;
        o.verifier_bin = if (value.len == 0) null else value;
    } else if (optionValue(args, i, "--model")) |value| {
        o.model_explicit = true;
        o.model = if (value.len == 0) null else value;
    } else if (optionValue(args, i, "--verifier-model")) |value| {
        o.verifier_model_explicit = true;
        o.verifier_model = if (value.len == 0) null else value;
    } else if (optionValue(args, i, "--reasoning-effort")) |value| {
        o.reasoning_explicit = true;
        o.reasoning_effort = if (value.len == 0) null else value;
    } else if (optionValue(args, i, "--verifier-reasoning-effort")) |value| {
        o.verifier_reasoning_explicit = true;
        o.verifier_reasoning_effort = if (value.len == 0) null else value;
    } else if (optionValue(args, i, "--log-dir")) |value| {
        if (value.len == 0) return .{ .err = .{ .missing_value = "--log-dir" } };
        o.log_dir = value;
    } else if (optionValue(args, i, "--context-mode")) |value| {
        o.context_mode = parseContextMode(value) orelse
            return .{ .err = .{ .invalid_loop_arguments = context_mode_usage } };
        std.debug.assert(o.context_mode != null);
    } else if (optionValue(args, i, "--compact-threshold")) |value| {
        if (isCompactClear(value)) {
            o.compact_threshold_pct = null;
        } else {
            o.compact_threshold_pct = parseCompactPercent(value) orelse
                return .{ .err = .{ .invalid_loop_arguments = compact_threshold_usage } };
        }
        o.compact_threshold_explicit = true;
        std.debug.assert(o.compact_threshold_explicit);
    } else if (optionValue(args, i, "--turn-timeout")) |value| {
        if (isTimeoutClear(value)) {
            o.turn_timeout_seconds = null;
        } else {
            const seconds = parseDuration(value) orelse
                return .{ .err = .{ .invalid_duration = value } };
            if (seconds == 0) return .{ .err = .{ .invalid_duration = value } };
            o.turn_timeout_seconds = seconds;
            std.debug.assert(o.turn_timeout_seconds.? > 0);
        }
        o.turn_timeout_explicit = true;
        std.debug.assert(o.turn_timeout_explicit);
    } else if (optionValue(args, i, "--context-window")) |value| {
        const tokens = parseInteger(u64, value) orelse
            return .{ .err = .{ .invalid_loop_arguments = context_window_usage } };
        if (tokens == 0) {
            return .{ .err = .{ .invalid_loop_arguments = context_window_usage } };
        }
        o.context_window = tokens;
        o.context_window_explicit = true;
        std.debug.assert(o.context_window.? > 0);
    } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--configure")) {
        o.configure = true;
        std.debug.assert(o.configure);
    } else if (std.mem.eql(u8, arg, "--objective")) {
        i.* += 1;
        if (i.* >= args.len or o.objective != null) {
            return commandFailure(.{
                .invalid_loop_arguments = "--objective requires one value",
            });
        }
        o.objective = args[i.*];
    } else if (std.mem.eql(u8, arg, "--sandbox")) {
        i.* += 1;
        if (i.* >= args.len) {
            return commandFailure(.{ .missing_value = "--sandbox" });
        }
        o.sandbox = std.meta.stringToEnum(SandboxPolicy, args[i.*]) orelse
            return commandFailure(.{ .invalid_loop_arguments = sandbox_usage });
        std.debug.assert(o.sandbox != null);
    } else if (std.mem.startsWith(u8, arg, "--sandbox=")) {
        const value = arg["--sandbox=".len..];
        o.sandbox = std.meta.stringToEnum(SandboxPolicy, value) orelse
            return commandFailure(.{ .invalid_loop_arguments = sandbox_usage });
        std.debug.assert(o.sandbox != null);
    } else if (std.mem.eql(u8, arg, "--yolo")) {
        o.yolo = true;
    } else return commandFailure(.{ .unknown_option = arg });
    std.debug.assert(i.* <= args.len);
    return null;
}

fn optionValue(args: []const []const u8, index: *usize, name: []const u8) ?[]const u8 {
    std.debug.assert(index.* < args.len);
    const arg = args[index.*];
    if (std.mem.eql(u8, arg, name)) {
        if (index.* + 1 >= args.len) return null;
        index.* += 1;
        std.debug.assert(index.* < args.len);
        return args[index.*];
    }
    if (arg.len > name.len and
        std.mem.startsWith(u8, arg, name) and
        arg[name.len] == '=')
    {
        return arg[name.len + 1 ..];
    }
    std.debug.assert(index.* <= args.len);
    return null;
}

fn needsValue(arg: []const u8) bool {
    const names = [_][]const u8{
        "--env",
        "--env-file",
        "--path-prepend",
        "--backend-bin",
        "--verifier-bin",
        "--model",
        "--verifier-model",
        "--reasoning-effort",
        "--verifier-reasoning-effort",
        "--log-dir",
        "--context-mode",
        "--compact-threshold",
        "--turn-timeout",
        "--context-window",
    };
    std.debug.assert(names.len == 14);
    for (names) |name| {
        std.debug.assert(name.len > 0);
        if (std.mem.eql(u8, arg, name)) return true;
    }
    return false;
}

pub fn parseEnvAssignment(value: []const u8) ?EnvEntry {
    const separator = std.mem.indexOfScalar(u8, value, '=') orelse return null;
    std.debug.assert(separator < value.len);
    const key = value[0..separator];
    std.debug.assert(key.len <= value.len);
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
    std.debug.assert(args.len > 0);
    std.debug.assert(std.mem.eql(u8, args[0], "update"));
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
            if (i >= args.len or status != null) {
                return commandFailure(.{
                    .invalid_loop_arguments = "--status requires one value",
                });
            }
            const value = args[i];
            i += 1;
            if (std.mem.eql(u8, value, "complete")) {
                status = .complete;
            } else if (std.mem.eql(u8, value, "blocked")) {
                status = .blocked;
            } else return commandFailure(.{
                .invalid_loop_arguments = "status must be complete or blocked",
            });
        } else if (std.mem.eql(u8, flag, "--summary")) {
            if (i >= args.len or summary != null) {
                return commandFailure(.{
                    .invalid_loop_arguments = "--summary requires one value",
                });
            }
            summary = args[i];
            std.debug.assert(summary != null);
            i += 1;
        } else return commandFailure(.{ .unknown_option = flag });
    }
    if (status == null) {
        return commandFailure(.{
            .invalid_loop_arguments = "update requires --status",
        });
    }
    std.debug.assert(status != null);
    return .{ .ok = .{ .update = .{ .id = id, .status = status.?, .summary = summary } } };
}

fn parseVerify(args: []const []const u8) LoopCommandResult {
    std.debug.assert(args.len > 0);
    std.debug.assert(args[0].len > 0);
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
            if (passed != null) {
                return commandFailure(.{
                    .invalid_loop_arguments = "choose exactly one of --pass or --fail",
                });
            }
            passed = std.mem.eql(u8, flag, "--pass");
        } else if (std.mem.eql(u8, flag, "--reason")) {
            if (i >= args.len or reason != null) {
                return commandFailure(.{
                    .invalid_loop_arguments = "--reason requires one value",
                });
            }
            reason = args[i];
            i += 1;
        } else return commandFailure(.{ .unknown_option = flag });
    }
    const inconsistent = passed == null or
        (passed.? and reason != null) or
        (!passed.? and reason == null);
    if (inconsistent) {
        return commandFailure(.{
            .invalid_loop_arguments = "verify requires --pass or --fail --reason <text>",
        });
    }
    std.debug.assert(passed != null);
    std.debug.assert(passed.? or reason != null);
    return .{ .ok = .{ .verify = .{ .id = id, .passed = passed.?, .reason = reason } } };
}

fn parseInteger(comptime T: type, value: []const u8) ?T {
    std.debug.assert(@typeInfo(T) == .int);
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
    std.debug.assert(factor > 0);
    const n = parseInteger(u64, value[0 .. value.len - 1]) orelse return null;
    const total = std.math.mul(u64, n, factor) catch null;
    std.debug.assert(total == null or total.? / factor == n);
    return total;
}
fn extra(value: []const u8) LoopCommandResult {
    return .{ .err = .{ .extra_arguments = value } };
}
