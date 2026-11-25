const std = @import("std");
pub const options = @import("loop_options.zig");
pub const stream = @import("loop_stream.zig");
pub const loop_log = @import("loop_log.zig");

pub const BackendKind = options.BackendKind;

pub const OnSessionId = *const fn (?*anyopaque, []const u8) anyerror!void;
pub const OnChildId = *const fn (?*anyopaque, ?std.process.Child.Id) void;

pub const TurnRequest = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: BackendKind,
    argv: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    loop_id: []const u8,
    loop_dir: []const u8,
    prompt: []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    event_context: ?*anyopaque = null,
    event_handler: ?stream.EventHandler = null,
    session_context: ?*anyopaque = null,
    on_session_id: ?OnSessionId = null,
    child_context: ?*anyopaque = null,
    on_child_id: ?OnChildId = null,
    diagnostics: ?*std.Io.Writer = null,
    log_pair: ?*loop_log.Pair = null,
    log_context: loop_log.Pair.Context = .{},
};

pub const TurnExecutionResult = struct {
    allocator: std.mem.Allocator,
    exit_code: i32,
    session_id: ?[]u8,
    tokens_used: u64,
    last_assistant_text: ?[]u8,
    stderr_tail: []u8,
    was_interrupted: bool,

    pub fn deinit(self: *TurnExecutionResult) void {
        if (self.session_id) |value| self.allocator.free(value);
        if (self.last_assistant_text) |value| self.allocator.free(value);
        self.allocator.free(self.stderr_tail);
        self.* = undefined;
    }
};

pub const PreflightRequest = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: BackendOptions,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    diagnostics: ?*std.Io.Writer = null,
};

pub const BackendRunner = struct {
    context: *anyopaque,
    runTurnFn: *const fn (context: *anyopaque, request: TurnRequest) anyerror!TurnExecutionResult,
    preflightFn: ?*const fn (context: *anyopaque, request: PreflightRequest) anyerror!void = null,

    pub fn preflight(self: BackendRunner, request: PreflightRequest) !void {
        if (self.preflightFn) |check| try check(self.context, request);
    }

    pub fn runTurn(self: BackendRunner, request: TurnRequest) anyerror!TurnExecutionResult {
        return self.runTurnFn(self.context, request);
    }
};

pub const RealBackendRunner = struct {
    pub fn runner(self: *RealBackendRunner) BackendRunner {
        return .{ .context = @ptrCast(self), .runTurnFn = RealBackendRunner.runTurn, .preflightFn = RealBackendRunner.preflight };
    }

    fn preflight(_: *anyopaque, request: PreflightRequest) !void {
        checkExecutable(request) catch |err| {
            if (request.diagnostics) |writer| {
                try writer.print("Cannot use backend executable '{s}': {s}\n", .{ request.config.backend_bin orelse @tagName(request.config.backend), @errorName(err) });
                try writer.flush();
            }
            return err;
        };
    }

    fn runTurn(context: *anyopaque, request: TurnRequest) anyerror!TurnExecutionResult {
        _ = context;
        return executeTurn(request);
    }
};

fn checkExecutable(request: PreflightRequest) !void {
    const command = request.config.backend_bin orelse @tagName(request.config.backend);
    if (command.len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidExecutable;
    if (std.mem.indexOfScalar(u8, command, '/') != null) return checkCandidate(request, command);
    var entries = std.mem.splitScalar(u8, request.environ_map.get("PATH") orelse "/usr/local/bin:/bin:/usr/bin", ':');
    var denied = false;
    while (entries.next()) |entry| {
        const candidate = try std.fmt.allocPrint(request.allocator, "{s}/{s}", .{ if (entry.len == 0) "." else entry, command });
        defer request.allocator.free(candidate);
        checkCandidate(request, candidate) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            error.AccessDenied, error.PermissionDenied, error.NotExecutable => {
                denied = true;
                continue;
            },
            else => return err,
        };
        return;
    }
    return if (denied) error.AccessDenied else error.FileNotFound;
}

fn checkCandidate(request: PreflightRequest, candidate: []const u8) !void {
    const resolved = try std.fs.path.resolve(request.allocator, &.{ request.cwd, candidate });
    defer request.allocator.free(resolved);
    const stat = try std.Io.Dir.cwd().statFile(request.io, resolved, .{});
    if (stat.kind != .file) return error.NotExecutable;
    try std.Io.Dir.cwd().access(request.io, resolved, .{ .execute = true });
}

fn spawnSelected(request: TurnRequest) !std.process.Child {
    const command = request.argv[0];
    if (std.mem.indexOfScalar(u8, command, '/') != null) return spawnCandidate(request, request.argv);
    const argv = try request.allocator.dupe([]const u8, request.argv);
    defer request.allocator.free(argv);
    const child_path = request.environ_map.get("PATH") orelse "/usr/local/bin:/bin:/usr/bin";
    var entries = std.mem.splitScalar(u8, child_path, ':');
    var denied = false;
    while (entries.next()) |entry| {
        const candidate = try std.fmt.allocPrint(request.allocator, "{s}/{s}", .{ if (entry.len == 0) "." else entry, command });
        defer request.allocator.free(candidate);
        argv[0] = candidate;
        return spawnCandidate(request, argv) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            error.AccessDenied => {
                denied = true;
                continue;
            },
            else => return err,
        };
    }
    return if (denied) error.AccessDenied else error.FileNotFound;
}

fn spawnCandidate(request: TurnRequest, argv: []const []const u8) !std.process.Child {
    return std.process.spawn(request.io, .{
        .argv = argv,
        .cwd = request.cwd,
        .environ_map = request.environ_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
}

pub const stderr_tail_capacity = 8 * 1024;
extern "c" fn kill(pid: std.posix.pid_t, signal_number: c_int) c_int;

fn stopChild(id: std.process.Child.Id) void {
    _ = kill(@intCast(id), @intCast(@backingInt(std.posix.SIG.KILL)));
}

pub fn executeTurn(request: TurnRequest) anyerror!TurnExecutionResult {
    try writePromptFile(request);

    var child = spawnSelected(request) catch |err| {
        if (err == error.FileNotFound) {
            if (request.diagnostics) |diagnostics| {
                try diagnostics.print("Backend executable '{s}' was not found (using child PATH)\n", .{request.argv[0]});
                try diagnostics.flush();
            }
            return error.BackendNotFound;
        }
        if (request.diagnostics) |diagnostics| {
            try diagnostics.print("Cannot launch backend executable '{s}': {s}\n", .{ request.argv[0], @errorName(err) });
            try diagnostics.flush();
        }
        return err;
    };
    defer child.kill(request.io);

    const child_id = child.id orelse return error.MissingChildId;
    if (request.on_child_id) |callback| callback(request.child_context, child_id);
    defer if (request.on_child_id) |callback| callback(request.child_context, null);

    const stdin_file = child.stdin orelse return error.MissingChildStdin;
    const stdout_file = child.stdout orelse return error.MissingChildStdout;
    const stderr_file = child.stderr orelse return error.MissingChildStderr;

    var stderr_drain = StderrDrain.init(request.io, stderr_file, request.log_pair, request.loop_id, request.log_context, child_id);
    var stderr_thread = try std.Thread.spawn(.{}, StderrDrain.run, .{&stderr_drain});
    var stdin_write = StdinWrite.init(request.io, stdin_file, request.prompt);
    var stdin_thread = std.Thread.spawn(.{}, StdinWrite.run, .{&stdin_write}) catch |err| {
        child.kill(request.io);
        stderr_thread.join();
        return err;
    };

    var accumulator: stream.TurnAccumulator = .{};
    defer accumulator.deinit(request.allocator);
    var callback_state = StreamCallbackState{
        .request = request,
        .child_id = child_id,
    };
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_reader = stdout_file.readerStreaming(request.io, &stdout_buffer);
    const stream_result = stream.readStreamRaw(request.allocator, &stdout_reader.interface, request.backend, &accumulator, &callback_state, StreamCallbackState.handle, &callback_state, if (request.log_pair != null) rawStdout else null);

    if (stream_result) |_| {} else |_| stopChild(child_id);
    if (callback_state.callback_error != null) stopChild(child_id);

    stdin_thread.join();
    stderr_thread.join();
    child.stdin = null;
    child.stderr = null;
    const term = try child.wait(request.io);

    try stream_result;
    if (callback_state.callback_error) |err| return err;
    if (stderr_drain.log_error) |err| return err;
    if (stdin_write.write_error) return error.ChildStdinWriteFailed;
    if (stderr_drain.read_error) return error.ChildStderrReadFailed;

    const stderr_tail = try stderr_drain.toOwnedSlice(request.allocator);
    errdefer request.allocator.free(stderr_tail);
    return buildTurnResult(request.allocator, term, accumulator, stderr_tail);
}

fn buildTurnResult(
    allocator: std.mem.Allocator,
    term: std.process.Child.Term,
    accumulator: stream.TurnAccumulator,
    stderr_tail: []u8,
) !TurnExecutionResult {
    const session_id = if (accumulator.session_id) |value| try allocator.dupe(u8, value) else null;
    errdefer if (session_id) |value| allocator.free(value);
    const last_assistant_text = if (accumulator.last_assistant_message) |value| try allocator.dupe(u8, value) else null;
    errdefer if (last_assistant_text) |value| allocator.free(value);
    return .{
        .allocator = allocator,
        .exit_code = switch (term) {
            .exited => |code| code,
            else => -1,
        },
        .session_id = session_id,
        .tokens_used = accumulator.tokens_used,
        .last_assistant_text = last_assistant_text,
        .stderr_tail = stderr_tail,
        .was_interrupted = term != .exited,
    };
}

fn writePromptFile(request: TurnRequest) !void {
    const prompt_path = try std.fmt.allocPrint(request.allocator, "{s}{c}current_prompt.md", .{
        request.loop_dir,
        std.Io.Dir.path.sep,
    });
    defer request.allocator.free(prompt_path);
    const file = try std.Io.Dir.cwd().createFile(request.io, prompt_path, .{ .truncate = true });
    defer file.close(request.io);
    try file.writeStreamingAll(request.io, request.prompt);
}

const StreamCallbackState = struct {
    request: TurnRequest,
    child_id: std.process.Child.Id,
    callback_error: ?anyerror = null,

    fn failed(self: *StreamCallbackState, err: anyerror) void {
        self.callback_error = err;
        stopChild(self.child_id);
    }

    pub fn handle(context: ?*anyopaque, event: stream.NormalizedEvent) void {
        const self: *StreamCallbackState = @ptrCast(@alignCast(context.?));
        if (event == .session_id and self.request.on_session_id != null and self.callback_error == null) {
            self.request.on_session_id.?(self.request.session_context, event.session_id) catch |err| {
                self.failed(err);
            };
        }
        if (self.request.event_handler) |handler| handler(self.request.event_context, event);
        if (self.request.log_pair) |pair| {
            const kind: []const u8, const payload: []const u8 = switch (event) {
                .session_id => |value| .{ "session", value },
                .assistant_text => |value| .{ "assistant", value },
                .tool_call => |tool| blk: {
                    pair.recordContext(self.request.io, self.request.loop_id, self.request.log_context, "tool", tool.name) catch |err| {
                        self.failed(err);
                    };
                    break :blk .{ "tool_detail", tool.detail };
                },
                .error_message => |value| .{ "error", value },
                .token_usage => |usage| blk: {
                    var buffer: [80]u8 = undefined;
                    const value = std.fmt.bufPrint(&buffer, "input={d} output={d} total={d}", .{ usage.input_tokens, usage.output_tokens, usage.total_tokens }) catch break :blk .{ "usage", "usage" };
                    pair.recordContext(self.request.io, self.request.loop_id, self.request.log_context, "usage", value) catch |err| {
                        self.failed(err);
                    };
                    return;
                },
                .ignored, .thinking => return,
            };
            pair.recordContext(self.request.io, self.request.loop_id, self.request.log_context, kind, payload) catch |err| {
                self.failed(err);
            };
        }
    }
};

fn rawStdout(context: ?*anyopaque, bytes: []const u8) anyerror!void {
    const state: *StreamCallbackState = @ptrCast(@alignCast(context.?));
    const request = state.request;
    if (state.callback_error) |err| return err;
    if (request.log_pair) |pair| pair.rawContext(request.io, request.loop_id, request.log_context, "stdout", bytes) catch |err| {
        state.failed(err);
        return err;
    };
}

const StdinWrite = struct {
    io: std.Io,
    file: std.Io.File,
    prompt: []const u8,
    write_error: bool = false,

    fn init(io: std.Io, file: std.Io.File, prompt: []const u8) StdinWrite {
        return .{ .io = io, .file = file, .prompt = prompt };
    }

    fn run(self: *StdinWrite) void {
        self.file.writeStreamingAll(self.io, self.prompt) catch {
            self.write_error = true;
        };
        self.file.close(self.io);
    }
};

const StderrDrain = struct {
    io: std.Io,
    file: std.Io.File,
    bytes: [stderr_tail_capacity]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    read_error: bool = false,
    log_error: ?anyerror = null,
    log_pair: ?*loop_log.Pair,
    loop_id: []const u8,
    log_context: loop_log.Pair.Context,
    child_id: std.process.Child.Id,

    fn init(io: std.Io, file: std.Io.File, log_pair: ?*loop_log.Pair, loop_id: []const u8, log_context: loop_log.Pair.Context, child_id: std.process.Child.Id) StderrDrain {
        return .{ .io = io, .file = file, .log_pair = log_pair, .loop_id = loop_id, .log_context = log_context, .child_id = child_id };
    }

    fn run(self: *StderrDrain) void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = self.file.readStreaming(self.io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => {
                    self.read_error = true;
                    break;
                },
            };
            if (count == 0) break;
            if (self.log_pair) |pair| {
                pair.rawContext(self.io, self.loop_id, self.log_context, "stderr", buffer[0..count]) catch |err| {
                    self.log_error = err;
                    stopChild(self.child_id);
                    break;
                };
                pair.stderr(self.io, self.loop_id, self.log_context, buffer[0..count]) catch |err| {
                    self.log_error = err;
                    stopChild(self.child_id);
                    break;
                };
            }
            self.append(buffer[0..count]);
        }
        self.file.close(self.io);
    }

    fn append(self: *StderrDrain, incoming: []const u8) void {
        if (incoming.len >= self.bytes.len) {
            @memcpy(&self.bytes, incoming[incoming.len - self.bytes.len ..]);
            self.start = 0;
            self.len = self.bytes.len;
            return;
        }
        for (incoming) |byte| {
            if (self.len < self.bytes.len) {
                self.bytes[(self.start + self.len) % self.bytes.len] = byte;
                self.len += 1;
            } else {
                self.bytes[self.start] = byte;
                self.start = (self.start + 1) % self.bytes.len;
            }
        }
    }

    fn toOwnedSlice(self: *const StderrDrain, allocator: std.mem.Allocator) ![]u8 {
        const result = try allocator.alloc(u8, self.len);
        const first = @min(self.len, self.bytes.len - self.start);
        @memcpy(result[0..first], self.bytes[self.start .. self.start + first]);
        if (first < self.len) @memcpy(result[first..], self.bytes[0 .. self.len - first]);
        return result;
    }
};

pub const Argv = struct {
    allocator: std.mem.Allocator,
    items: [][]const u8,

    pub fn deinit(self: *Argv) void {
        for (self.items) |item| self.allocator.free(item);
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

pub const ChildEnvironment = struct {
    map: std.process.Environ.Map,

    pub fn deinit(self: *ChildEnvironment) void {
        self.map.deinit();
        self.* = undefined;
    }
};

pub const BackendOptions = struct {
    backend: BackendKind,
    sandbox: ?options.SandboxPolicy = null,
    legacy_policy_passthrough: bool = false,
    backend_bin: ?[]const u8 = null,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    yolo: bool = false,
    extra_args: []const []const u8 = &.{},
};

pub fn validatePolicy(config: BackendOptions, diagnostic: ?*std.Io.Writer) !void {
    if (config.model) |model| {
        if (std.mem.indexOfScalar(u8, model, 0) != null) return error.InvalidModel;
    }
    if (config.reasoning_effort) |effort| {
        const allowed = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
        var supported = false;
        for (allowed) |value| if (std.mem.eql(u8, value, effort)) {
            supported = true;
            break;
        };
        if (!supported) {
            if (diagnostic) |writer| try writer.print("Unsupported reasoning effort {s} for {s}\n", .{ effort, @tagName(config.backend) });
            return error.UnsupportedReasoningEffort;
        }
        if (conflictingNativeReasoning(config.backend, config.extra_args)) |arg| {
            if (diagnostic) |writer| try writer.print("Structured reasoning effort conflicts with native argument {s}\n", .{arg});
            return error.ConflictingNativeReasoning;
        }
    }
    if (config.yolo and config.sandbox != null) {
        if (diagnostic) |writer| try writer.writeAll("sandbox and yolo cannot both be selected\n");
        return error.ConflictingPolicy;
    }
    if (config.sandbox) |policy| {
        if (policy == .@"read-only") {
            if (diagnostic) |writer| try writer.writeAll("read-only cannot run a supervised loop: Matcha callbacks must write the loop store; no writable exception is added automatically. Choose workspace-write for Codex or backend-default.\n");
            return error.ReadOnlyPreventsCallbacks;
        }
        if (config.backend != .codex and policy != .@"backend-default") {
            if (diagnostic) |writer| try writer.print("Backend {s} cannot enforce sandbox {s} independently of approvals. Supported sandbox choices: backend-default. --yolo is a separate explicit bypass.\n", .{ @tagName(config.backend), @tagName(policy) });
            return error.UnsupportedSandboxPolicy;
        }
    }
    if (config.sandbox != null or (config.yolo and !config.legacy_policy_passthrough)) {
        if (conflictingNativePolicy(config.backend, config.extra_args)) |arg| {
            if (diagnostic) |writer| try writer.print("Structured permission policy conflicts with native argument {s}; remove one policy source.\n", .{arg});
            return error.ConflictingNativePolicy;
        }
    }
}

fn conflictingNativeReasoning(kind: BackendKind, args: []const []const u8) ?[]const u8 {
    for (args, 0..) |arg, index| {
        switch (kind) {
            .codex => {
                if (std.mem.startsWith(u8, arg, "model_reasoning_effort=")) return arg;
                if (std.mem.startsWith(u8, arg, "--config=model_reasoning_effort=")) return arg;
                if (std.mem.startsWith(u8, arg, "-cmodel_reasoning_effort=")) return arg;
                if ((std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) and index + 1 < args.len and std.mem.startsWith(u8, args[index + 1], "model_reasoning_effort=")) return arg;
            },
            .droid => if (std.mem.eql(u8, arg, "-r") or flagMatches(arg, "--reasoning-effort")) return arg,
            .agy => if (flagMatches(arg, "--effort")) return arg,
        }
    }
    return null;
}

fn flagMatches(arg: []const u8, flag: []const u8) bool {
    return std.mem.eql(u8, arg, flag) or (std.mem.startsWith(u8, arg, flag) and arg.len > flag.len and arg[flag.len] == '=');
}

fn codexPolicyConfig(raw_value: []const u8) bool {
    const value = if (std.mem.startsWith(u8, raw_value, "=")) raw_value[1..] else raw_value;
    const key = std.mem.trim(u8, value[0 .. std.mem.indexOfScalar(u8, value, '=') orelse value.len], " \t\"'");
    return std.mem.eql(u8, key, "sandbox_mode") or std.mem.eql(u8, key, "approval_policy") or
        std.mem.eql(u8, key, "sandbox_permissions") or std.mem.eql(u8, key, "sandbox_workspace_write") or
        std.mem.startsWith(u8, key, "sandbox_workspace_write.") or std.mem.startsWith(u8, key, "approval_policy.");
}

fn conflictingNativePolicy(kind: BackendKind, args: []const []const u8) ?[]const u8 {
    for (args, 0..) |arg, i| {
        const flags: []const []const u8 = switch (kind) {
            .codex => &.{ "-s", "--sandbox", "-a", "--ask-for-approval", "--full-auto", "--approve-for-me", "--yolo", "--dangerously-bypass-approvals-and-sandbox", "--add-dir" },
            .droid => &.{ "--auto", "--skip-permissions-unsafe", "--settings" },
            .agy => &.{ "--sandbox", "--mode", "--dangerously-skip-permissions", "--settings" },
        };
        for (flags) |flag| if (flagMatches(arg, flag)) return arg;
        if (kind == .codex) {
            if ((std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) and i + 1 < args.len and codexPolicyConfig(args[i + 1])) return arg;
            if (std.mem.startsWith(u8, arg, "--config=") and codexPolicyConfig(arg["--config=".len..])) return arg;
            if (std.mem.startsWith(u8, arg, "-c") and arg.len > 2 and codexPolicyConfig(arg[2..])) return arg;
            if ((std.mem.startsWith(u8, arg, "-s") or std.mem.startsWith(u8, arg, "-a")) and arg.len > 2 and arg[1] != '-') return arg;
        }
    }
    return null;
}

pub fn buildArgv(
    allocator: std.mem.Allocator,
    config: BackendOptions,
    loop_dir: []const u8,
    session_id: ?[]const u8,
    prompt_file: []const u8,
) !Argv {
    try validatePolicy(config, null);
    var builder = ArgvBuilder.init(allocator);
    errdefer builder.deinit();

    switch (config.backend) {
        .codex => try buildCodex(&builder, config, loop_dir, session_id),
        .droid => try buildDroid(&builder, config, session_id, prompt_file),
        .agy => try buildAgy(&builder, config, loop_dir, session_id),
    }
    return builder.finish();
}

fn buildCodex(builder: *ArgvBuilder, config: BackendOptions, loop_dir: []const u8, session_id: ?[]const u8) !void {
    try builder.add(config.backend_bin orelse "codex");
    try builder.add("exec");
    if (config.yolo) {
        try builder.add("--dangerously-bypass-approvals-and-sandbox");
    } else if (config.sandbox) |policy| {
        if (policy != .@"backend-default") {
            try builder.add("--sandbox");
            try builder.add(@tagName(policy));
            if (policy == .@"workspace-write") {
                try builder.add("--add-dir");
                try builder.add(loop_dir);
            }
        }
    } else {
        if (!hasSandboxOverride(config.extra_args)) {
            try builder.add("-s");
            try builder.add("workspace-write");
        }
        try builder.add("--add-dir");
        try builder.add(loop_dir);
    }
    if (config.model) |model| {
        try builder.add("--model");
        try builder.add(model);
    }
    if (config.reasoning_effort) |effort| {
        try builder.add("-c");
        const setting = try std.fmt.allocPrint(builder.allocator, "model_reasoning_effort=\"{s}\"", .{effort});
        defer builder.allocator.free(setting);
        try builder.add(setting);
    }
    try builder.addMany(config.extra_args);
    if (session_id) |id| {
        try builder.add("resume");
        try builder.add("--json");
        try builder.add(id);
        try builder.add("-");
    } else {
        try builder.add("--json");
        try builder.add("-");
    }
}

fn hasSandboxOverride(args: []const []const u8) bool {
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--sandbox")) return i + 1 < args.len;
        if (std.mem.startsWith(u8, arg, "--sandbox=")) return true;
    }
    return false;
}

fn buildDroid(builder: *ArgvBuilder, config: BackendOptions, session_id: ?[]const u8, prompt_file: []const u8) !void {
    try builder.add(config.backend_bin orelse "droid");
    try builder.add("exec");
    if (config.yolo) {
        try builder.add("--skip-permissions-unsafe");
    } else if (config.sandbox == null) {
        try builder.add("--auto");
        try builder.add("high");
    }
    if (session_id) |id| {
        try builder.add("-s");
        try builder.add(id);
    }
    if (config.model) |model| {
        try builder.add("-m");
        try builder.add(model);
    }
    if (config.reasoning_effort) |effort| {
        try builder.add("--reasoning-effort");
        try builder.add(effort);
    }
    try builder.addMany(config.extra_args);
    try builder.add("-o");
    try builder.add("stream-json");
    try builder.add("-f");
    try builder.add(prompt_file);
}

fn buildAgy(builder: *ArgvBuilder, config: BackendOptions, loop_dir: []const u8, session_id: ?[]const u8) !void {
    try builder.add(config.backend_bin orelse "agy");
    if (config.yolo) {
        try builder.add("--dangerously-skip-permissions");
    } else if (config.sandbox == null) {
        try builder.add("--mode");
        try builder.add("auto");
    }
    if (config.sandbox == null) {
        try builder.add("--add-dir");
        try builder.add(loop_dir);
    }
    if (session_id) |id| {
        try builder.add("--conversation");
        try builder.add(id);
    }
    if (config.model) |model| {
        try builder.add("--model");
        try builder.add(model);
    }
    if (config.reasoning_effort) |effort| {
        try builder.add("--effort");
        try builder.add(effort);
    }
    try builder.addMany(config.extra_args);
    try builder.add("--output-format");
    try builder.add("stream-json");
}

pub fn buildChildEnvironment(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent: *const std.process.Environ.Map,
    loop_id: []const u8,
) !ChildEnvironment {
    return buildChildEnvironmentConfigured(allocator, io, parent, loop_id, &.{}, &.{});
}

pub fn buildChildEnvironmentConfigured(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent: *const std.process.Environ.Map,
    loop_id: []const u8,
    overrides: []const options.EnvEntry,
    path_prepend: []const []const u8,
) !ChildEnvironment {
    const executable_dir = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(executable_dir);
    return buildChildEnvironmentWithSettings(allocator, parent, loop_id, executable_dir, overrides, path_prepend);
}

pub fn buildChildEnvironmentWithBinaryDir(
    allocator: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    loop_id: []const u8,
    binary_dir: []const u8,
) !ChildEnvironment {
    return buildChildEnvironmentWithSettings(allocator, parent, loop_id, binary_dir, &.{}, &.{});
}

pub fn buildChildEnvironmentWithSettings(
    allocator: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    loop_id: []const u8,
    binary_dir: []const u8,
    overrides: []const options.EnvEntry,
    path_prepend: []const []const u8,
) !ChildEnvironment {
    var map = try parent.clone(allocator);
    errdefer map.deinit();
    for (overrides) |entry| {
        if (!options.validEnvKey(entry.key)) return error.InvalidEnvironmentKey;
        try map.put(entry.key, entry.value);
    }
    try map.put("MATCHA_LOOP_ID", loop_id);

    const old_path = map.get("PATH") orelse "";
    const separator: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(allocator);
    try path.appendSlice(allocator, binary_dir);
    for (path_prepend) |entry| {
        if (entry.len == 0) return error.InvalidPathPrepend;
        try path.append(allocator, separator);
        try path.appendSlice(allocator, entry);
    }
    if (old_path.len > 0) {
        try path.append(allocator, separator);
        try path.appendSlice(allocator, old_path);
    }
    try map.put("PATH", path.items);
    return .{ .map = map };
}

pub fn formatNativeResumeCommand(allocator: std.mem.Allocator, backend: BackendKind, backend_bin: ?[]const u8, session_id: []const u8) ![]u8 {
    const command = try quoteShellWord(allocator, backend_bin orelse @tagName(backend));
    defer allocator.free(command);
    const session = try quoteShellWord(allocator, session_id);
    defer allocator.free(session);
    const attach = switch (backend) {
        .codex => "resume",
        .droid => "-r",
        .agy => "--conversation",
    };
    return std.fmt.allocPrint(allocator, "{s} {s} {s}", .{ command, attach, session });
}

fn quoteShellWord(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-";
    if (value.len > 0 and std.mem.indexOfNone(u8, value, safe) == null) return allocator.dupe(u8, value);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |byte| {
        if (byte == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, byte);
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

const ArgvBuilder = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn init(allocator: std.mem.Allocator) ArgvBuilder {
        return .{ .allocator = allocator };
    }

    fn add(self: *ArgvBuilder, value: []const u8) !void {
        const owned = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned);
        try self.items.append(self.allocator, owned);
    }

    fn addMany(self: *ArgvBuilder, values: []const []const u8) !void {
        for (values) |value| try self.add(value);
    }

    fn finish(self: *ArgvBuilder) !Argv {
        return .{ .allocator = self.allocator, .items = try self.items.toOwnedSlice(self.allocator) };
    }

    fn deinit(self: *ArgvBuilder) void {
        for (self.items.items) |item| self.allocator.free(item);
        self.items.deinit(self.allocator);
    }
};
