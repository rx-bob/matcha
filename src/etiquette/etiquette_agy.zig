const std = @import("std");

pub const etiquette = @import("etiquette.zig");
pub const etiquette_hooks = @import("etiquette_hooks.zig");

pub const max_event_bytes: usize = etiquette_hooks.max_event_bytes;

pub const StartupInterval = etiquette_hooks.StartupInterval;
pub const HandleOptions = etiquette_hooks.HandleOptions;

pub const max_scan_bytes: usize = 1024 * 1024;

pub const max_line_bytes: usize = 1024 * 1024;

pub const observed_cli_version = "1.5.17";

pub const EventKind = enum {
    session_start,
    pre_invocation,
    post_invocation,
    pre_tool_use,
    post_tool_use,
    stop,
    unknown,
};

pub const Event = struct {
    conversationId: ?[]const u8 = null,
    hookEventName: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    workspacePaths: ?[]const []const u8 = null,
    transcriptPath: ?[]const u8 = null,
    invocationNum: ?u64 = null,
    initialNumSteps: ?u64 = null,
    lastUserInput: ?[]const u8 = null,
    modelName: ?[]const u8 = null,

    pub fn kind(self: Event) EventKind {
        std.debug.assert(self.hookEventName == null or
            self.hookEventName.?.len <= std.math.maxInt(u32));
        const resolved = kindFromName(self.hookEventName);
        std.debug.assert(self.hookEventName != null or resolved == .unknown);
        return resolved;
    }

    pub fn transcriptPathOrNull(self: Event) ?[]const u8 {
        const path = self.transcriptPath orelse return null;
        std.debug.assert(path.len <= std.math.maxInt(u32));
        const result: ?[]const u8 = if (path.len == 0) null else path;
        std.debug.assert(result == null or result.?.len > 0);
        return result;
    }

    pub fn workspacePathList(self: Event) []const []const u8 {
        const paths = self.workspacePaths orelse &.{};
        std.debug.assert(paths.len <= std.math.maxInt(u32));
        for (paths) |path| std.debug.assert(path.len <= std.math.maxInt(u32));
        return paths;
    }
};

pub fn kindFromName(name: ?[]const u8) EventKind {
    const value = name orelse return .unknown;
    std.debug.assert(value.len <= std.math.maxInt(u32));
    if (std.mem.eql(u8, value, "SessionStart")) return .session_start;
    if (std.mem.eql(u8, value, "PreInvocation")) return .pre_invocation;
    if (std.mem.eql(u8, value, "PostInvocation")) return .post_invocation;
    if (std.mem.eql(u8, value, "PreToolUse")) return .pre_tool_use;
    if (std.mem.eql(u8, value, "PostToolUse")) return .post_tool_use;
    if (std.mem.eql(u8, value, "Stop")) return .stop;
    return .unknown;
}

pub fn kindFromCommandName(name: []const u8) ?EventKind {
    std.debug.assert(name.len <= std.math.maxInt(u32));
    if (std.mem.eql(u8, name, "session-start")) return .session_start;
    if (std.mem.eql(u8, name, "pre-invocation")) return .pre_invocation;
    return null;
}

pub const SystemMessage = struct {
    systemMessage: []const u8,
};

pub const InjectStep = struct {
    systemMessage: SystemMessage,
};

pub const InjectOutput = struct {
    injectSteps: []const InjectStep,
};

pub fn injectStepsAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    const encoded = try std.json.Stringify.valueAlloc(allocator, InjectOutput{
        .injectSteps = &.{.{ .systemMessage = .{ .systemMessage = text } }},
    }, .{});
    std.debug.assert(encoded.len > text.len);
    return encoded;
}

pub fn neutralAlloc(allocator: std.mem.Allocator) ![]u8 {
    const encoded = try allocator.dupe(u8, "{}");
    std.debug.assert(encoded.len == "{}".len);
    return encoded;
}

pub const EventParseError = std.mem.Allocator.Error || error{InvalidHookEvent};

pub fn parseEvent(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) EventParseError!std.json.Parsed(Event) {
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    var parsed = std.json.parseFromSlice(Event, allocator, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHookEvent,
    };
    errdefer parsed.deinit();
    if (parsed.value.conversationId == null or parsed.value.conversationId.?.len == 0)
        return error.InvalidHookEvent;
    std.debug.assert(parsed.value.conversationId.?.len > 0);
    std.debug.assert(parsed.value.conversationId.?.len <= bytes.len);
    return parsed;
}

pub const Cursor = struct {
    offset: u64 = 0,
    records: u64 = 0,
    user_inputs: u64 = 0,
    discarding_long_line: bool = false,
};

pub const TranscriptStatus = enum {
    scanned,
    unchanged,
    missing,
    line_too_long,
    read_failed,
};

pub const TranscriptUpdate = struct {
    status: TranscriptStatus,
    cursor: Cursor,
    new_user_submissions: u64 = 0,
    truncated: bool = false,

    pub fn hasNewSubmission(self: TranscriptUpdate) bool {
        std.debug.assert(self.cursor.records >= self.cursor.user_inputs);
        return self.new_user_submissions > 0;
    }
};

pub fn scanTranscript(
    allocator: std.mem.Allocator,
    io: std.Io,
    transcript_path: []const u8,
    cursor: Cursor,
    first_relevant_record: u64,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!TranscriptUpdate {
    if (transcript_path.len == 0)
        return .{ .status = .missing, .cursor = cursor };
    std.debug.assert(transcript_path.len > 0);
    std.debug.assert(transcript_path.len <= std.math.maxInt(u32));

    const opened = openTranscript(io, transcript_path, diagnostics);
    if (opened == .missing) return .{ .status = .missing, .cursor = cursor };
    if (opened == .failed) return .{ .status = .read_failed, .cursor = cursor };
    std.debug.assert(opened == .ready);
    const file = opened.ready.file;
    defer file.close(io);

    var active = cursor;
    var truncated = false;
    if (opened.ready.size < active.offset) {
        active = .{};
        truncated = true;
    }
    if (opened.ready.size == active.offset)
        return .{ .status = .unchanged, .cursor = active, .truncated = truncated };

    const bytes = (try readWindow(
        allocator,
        io,
        file,
        transcript_path,
        active.offset,
        opened.ready.size,
        diagnostics,
    )) orelse return .{ .status = .read_failed, .cursor = cursor };
    defer allocator.free(bytes);

    const outcome = try scanLines(
        allocator,
        bytes,
        transcript_path,
        active,
        first_relevant_record,
        &active.discarding_long_line,
        diagnostics,
    );
    return finishScan(cursor, active, truncated, bytes.len, outcome);
}

const OpenedTranscript = union(enum) {
    missing,
    failed,
    ready: struct {
        file: std.Io.File,
        size: u64,
    },
};

fn openTranscript(
    io: std.Io,
    transcript_path: []const u8,
    diagnostics: ?*std.Io.Writer,
) OpenedTranscript {
    std.debug.assert(transcript_path.len > 0);
    std.debug.assert(transcript_path.len <= std.math.maxInt(u32));
    const file = openFile(io, transcript_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .missing,
        else => {
            report(
                diagnostics,
                "agy etiquette: cannot open transcript {s}: {s}\n",
                .{ transcript_path, @errorName(err) },
            );
            return .failed;
        },
    };
    const stat = file.stat(io) catch |err| {
        report(
            diagnostics,
            "agy etiquette: cannot stat transcript {s}: {s}\n",
            .{ transcript_path, @errorName(err) },
        );
        file.close(io);
        return .failed;
    };
    if (stat.kind != .file) {
        report(
            diagnostics,
            "agy etiquette: transcript is not a regular file: {s}\n",
            .{transcript_path},
        );
        file.close(io);
        return .failed;
    }
    return .{ .ready = .{ .file = file, .size = stat.size } };
}

fn readWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    transcript_path: []const u8,
    offset: u64,
    size: u64,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!?[]u8 {
    std.debug.assert(transcript_path.len > 0);
    std.debug.assert(size > offset);
    const remaining = size - offset;
    std.debug.assert(remaining > 0);
    const to_read: usize = @intCast(@min(remaining, max_scan_bytes));
    std.debug.assert(to_read <= max_scan_bytes);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    reader.seekTo(offset) catch |err| {
        report(
            diagnostics,
            "agy etiquette: cannot seek transcript {s}: {s}\n",
            .{ transcript_path, @errorName(err) },
        );
        return null;
    };
    return reader.interface.readAllocAll(allocator, to_read) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        report(
            diagnostics,
            "agy etiquette: cannot read transcript {s}: {s}\n",
            .{ transcript_path, @errorName(err) },
        );
        return null;
    };
}

const ScanOutcome = struct {
    consumed: usize = 0,
    records_added: u64 = 0,
    total_users: u64 = 0,
    turn_users: u64 = 0,
    status: TranscriptStatus = .scanned,
};

fn scanLines(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    transcript_path: []const u8,
    base: Cursor,
    first_relevant_record: u64,
    discarding: *bool,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!ScanOutcome {
    std.debug.assert(transcript_path.len > 0);
    std.debug.assert(bytes.len <= max_scan_bytes);
    std.debug.assert(base.offset <= std.math.maxInt(u64) - bytes.len);

    var consumed: usize = 0;
    var outcome: ScanOutcome = .{};

    scan: while (true) {
        if (discarding.*) {
            if (std.mem.indexOfScalarPos(u8, bytes, consumed, '\n')) |newline| {
                consumed = newline + 1;
                outcome.records_added +|= 1;
                discarding.* = false;
                outcome.status = .scanned;
                continue :scan;
            }
            consumed = bytes.len;
            outcome.status = .line_too_long;
            break :scan;
        }

        const newline = std.mem.indexOfScalarPos(u8, bytes, consumed, '\n') orelse {
            const partial_len = bytes.len - consumed;
            if (partial_len >= max_line_bytes) {
                report(diagnostics, "agy etiquette: transcript record exceeds {d} bytes at " ++
                    "{s}:{d}\n", .{
                    max_line_bytes,
                    transcript_path,
                    base.offset + consumed,
                });
                discarding.* = true;
                consumed = bytes.len;
                outcome.status = .line_too_long;
            }
            break :scan;
        };

        const line = bytes[consumed..newline];
        consumed = newline + 1;
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue :scan;

        const record_index_fallback = base.records +| outcome.records_added;
        outcome.records_added +|= 1;
        const record = try readRecord(allocator, line, diagnostics) orelse continue :scan;
        const record_index = record.step_index orelse record_index_fallback;
        if (record.is_user_input) {
            outcome.total_users +|= 1;
            if (record_index >= first_relevant_record) outcome.turn_users +|= 1;
        }
    }

    std.debug.assert(consumed <= bytes.len);
    std.debug.assert(outcome.records_added <= consumed);
    outcome.consumed = consumed;
    return outcome;
}

fn finishScan(
    cursor: Cursor,
    active_in: Cursor,
    truncated: bool,
    bytes_len: usize,
    outcome: ScanOutcome,
) TranscriptUpdate {
    std.debug.assert(outcome.consumed <= bytes_len);
    std.debug.assert(outcome.records_added <= outcome.consumed);
    var active = active_in;
    active.offset +|= outcome.consumed;
    active.records +|= outcome.records_added;
    std.debug.assert(active.offset >= cursor.offset or truncated);
    std.debug.assert(active.records >= cursor.records or truncated);
    var turn_users = outcome.turn_users;
    if (truncated) {
        active.user_inputs = outcome.total_users;
        turn_users = 0;
    } else {
        active.user_inputs +|= outcome.total_users;
    }
    const status: TranscriptStatus =
        if (outcome.consumed == 0 and outcome.status == .scanned) .unchanged else outcome.status;
    std.debug.assert(status != .missing);
    return .{
        .status = status,
        .cursor = active,
        .new_user_submissions = turn_users,
        .truncated = truncated,
    };
}

const RecordInfo = struct {
    step_index: ?u64 = null,
    is_user_input: bool = false,
};

fn readRecord(
    allocator: std.mem.Allocator,
    line: []const u8,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!?RecordInfo {
    std.debug.assert(line.len > 0);
    std.debug.assert(line.len <= std.math.maxInt(u32));
    const Record = struct {
        step_index: ?u64 = null,
        source: ?[]const u8 = null,
        type: ?[]const u8 = null,
    };
    var parsed = std.json.parseFromSlice(Record, allocator, line, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            report(
                diagnostics,
                "agy etiquette: skipping malformed transcript line: {s}\n",
                .{@errorName(err)},
            );
            return null;
        },
    };
    defer parsed.deinit();
    const source = parsed.value.source orelse return .{ .step_index = parsed.value.step_index };
    const record_type = parsed.value.type orelse return .{ .step_index = parsed.value.step_index };
    return .{
        .step_index = parsed.value.step_index,
        .is_user_input = std.mem.eql(
            u8,
            source,
            "USER_EXPLICIT",
        ) and std.mem.eql(u8, record_type, "USER_INPUT"),
    };
}

pub const CwdResolution = union(enum) {
    resolved: []const u8,
    ambiguous: Ambiguity,

    pub const Ambiguity = struct {
        reason: Reason,
        workspace_paths: []const []const u8,
        hook_cwd: ?[]const u8,

        pub const Reason = enum {
            no_workspaces,
            multiple_workspaces,
            workspace_not_absolute,
            cwd_mismatch,
            cwd_not_absolute,
        };
    };

    pub fn path(self: CwdResolution) ?[]const u8 {
        const result: ?[]const u8 = switch (self) {
            .resolved => |value| value,
            .ambiguous => null,
        };
        std.debug.assert((result != null) == (self == .resolved));
        return result;
    }
};

pub fn resolveAgentCwd(io: std.Io, event: Event) CwdResolution {
    const workspaces = event.workspacePathList();
    if (workspaces.len == 0)
        return .{ .ambiguous = .{
            .reason = .no_workspaces,
            .workspace_paths = workspaces,
            .hook_cwd = event.cwd,
        } };

    const workspace = workspaces[0];
    std.debug.assert(workspaces.len > 0);
    if (!std.fs.path.isAbsolute(workspace))
        return .{ .ambiguous = .{
            .reason = .workspace_not_absolute,
            .workspace_paths = workspaces,
            .hook_cwd = event.cwd,
        } };
    std.debug.assert(std.fs.path.isAbsolute(workspace));
    for (workspaces[1..]) |other| {
        if (!samePath(io, workspace, other))
            return .{ .ambiguous = .{
                .reason = .multiple_workspaces,
                .workspace_paths = workspaces,
                .hook_cwd = event.cwd,
            } };
    }

    if (event.cwd) |hook_cwd| {
        if (!std.fs.path.isAbsolute(hook_cwd))
            return .{ .ambiguous = .{
                .reason = .cwd_not_absolute,
                .workspace_paths = workspaces,
                .hook_cwd = event.cwd,
            } };
        if (!samePath(io, hook_cwd, workspace))
            return .{ .ambiguous = .{
                .reason = .cwd_mismatch,
                .workspace_paths = workspaces,
                .hook_cwd = event.cwd,
            } };
    }
    std.debug.assert(workspace.len > 0);
    return .{ .resolved = workspace };
}

pub fn samePath(io: std.Io, left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len <= std.math.maxInt(u32));
    std.debug.assert(right.len <= std.math.maxInt(u32));
    const trimmed_left = trimTrailingSeparators(left);
    const trimmed_right = trimTrailingSeparators(right);
    std.debug.assert(trimmed_left.len <= left.len);
    std.debug.assert(trimmed_right.len <= right.len);
    if (std.mem.eql(u8, trimmed_left, trimmed_right)) return true;
    if (!std.fs.path.isAbsolute(trimmed_left) or
        !std.fs.path.isAbsolute(trimmed_right)) return false;

    var left_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var right_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const canonical_left = canonicalPath(io, trimmed_left, &left_buffer) orelse return false;
    const canonical_right = canonicalPath(io, trimmed_right, &right_buffer) orelse return false;
    return std.mem.eql(u8, canonical_left, canonical_right);
}

pub fn canonicalPath(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    std.debug.assert(path.len <= std.math.maxInt(u32));
    std.debug.assert(buffer.len > 0);
    const length = std.Io.Dir.realPathFileAbsolute(io, path, buffer) catch return null;
    std.debug.assert(length <= buffer.len);
    return buffer[0..length];
}

fn trimTrailingSeparators(path: []const u8) []const u8 {
    var end = path.len;
    std.debug.assert(end <= std.math.maxInt(u32));
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    std.debug.assert(end <= path.len);
    return path[0..end];
}

pub const Observation = struct {
    kind: EventKind,
    conversation_id: []const u8,
    cwd: CwdResolution,
    transcript: ?TranscriptUpdate = null,

    pub fn agentCwd(self: Observation) ?[]const u8 {
        const result = self.cwd.path();
        std.debug.assert(result != null or self.cwd == .ambiguous);
        return result;
    }

    pub fn newUserSubmission(self: Observation) bool {
        const update = self.transcript orelse return false;
        return update.hasNewSubmission();
    }
};

pub fn observeEvent(
    allocator: std.mem.Allocator,
    io: std.Io,
    event: Event,
    cursor: Cursor,
    diagnostics: ?*std.Io.Writer,
) EventParseError!Observation {
    const kind = event.kind();
    const observation = try observeEventKind(allocator, io, event, kind, cursor, diagnostics);
    std.debug.assert(observation.kind == kind);
    return observation;
}

pub fn observeEventKind(
    allocator: std.mem.Allocator,
    io: std.Io,
    event: Event,
    kind: EventKind,
    cursor: Cursor,
    diagnostics: ?*std.Io.Writer,
) EventParseError!Observation {
    const conversation_id = event.conversationId orelse return error.InvalidHookEvent;
    if (conversation_id.len == 0) return error.InvalidHookEvent;
    std.debug.assert(conversation_id.len > 0);
    std.debug.assert(conversation_id.len <= std.math.maxInt(u32));

    var transcript: ?TranscriptUpdate = null;
    if (kind == .pre_invocation) {
        if (event.transcriptPathOrNull()) |path| {
            std.debug.assert(path.len > 0);
            const first_relevant_record: u64 =
                if (event.initialNumSteps) |steps| if (steps > 0) steps - 1 else 0 else 0;
            transcript = try scanTranscript(
                allocator,
                io,
                path,
                cursor,
                first_relevant_record,
                diagnostics,
            );
        } else {
            reportDiagnostics(
                diagnostics,
                "agy etiquette: PreInvocation without transcriptPath; " ++
                    "no user-turn boundary available\n",
            );
            transcript = .{ .status = .missing, .cursor = cursor };
        }
    }
    std.debug.assert(kind == .pre_invocation or transcript == null);
    return .{
        .kind = kind,
        .conversation_id = conversation_id,
        .cwd = resolveAgentCwd(io, event),
        .transcript = transcript,
    };
}

pub fn handle(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: HandleOptions,
    kind: EventKind,
    input: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    std.debug.assert(input.len <= max_event_bytes);
    if (etiquette_hooks.isManagedChild(environment)) {
        try writeNeutral(allocator, stdout);
        return;
    }

    var parsed = parseEvent(allocator, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHookEvent => {
            try stderr.writeAll("agy hook: invalid hook event JSON on stdin.\n");
            try writeNeutral(allocator, stdout);
            return;
        },
    };
    defer parsed.deinit();

    const effective = if (kind == .unknown) parsed.value.kind() else kind;
    switch (effective) {
        .session_start => try handleSessionStart(
            allocator,
            io,
            environment,
            options,
            parsed.value,
            stdout,
            stderr,
        ),
        .pre_invocation => try handlePreInvocation(
            allocator,
            io,
            options,
            parsed.value,
            stdout,
            stderr,
        ),
        .post_invocation, .pre_tool_use, .post_tool_use, .stop, .unknown => try writeNeutral(
            allocator,
            stdout,
        ),
    }
}

fn handleSessionStart(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: HandleOptions,
    event: Event,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const session_id = event.conversationId orelse {
        try stderr.writeAll("agy SessionStart hook: missing conversationId.\n");
        try writeNeutral(allocator, stdout);
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("agy SessionStart hook: conversationId is empty or too long.\n");
        try writeNeutral(allocator, stdout);
        return;
    }
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    const resolution = resolveAgentCwd(io, event);
    const cwd = resolution.path() orelse {
        reportAmbiguousCwd(stderr, "SessionStart", resolution);
        try writeNeutral(allocator, stdout);
        return;
    };
    std.debug.assert(cwd.len > 0);

    const interval = options.startup_interval.get() catch |err| interval: {
        try stderr.print("agy SessionStart hook: cannot read reminder interval: {s}; " ++
            "using {d}.\n", .{
            @errorName(err),
            etiquette.default_reminder_every,
        });
        break :interval etiquette.default_reminder_every;
    };

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "agy SessionStart hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
        try writeNeutral(allocator, stdout);
        return;
    };
    defer store.deinit();

    try startAndEmit(
        allocator,
        io,
        environment,
        &store,
        session_id,
        cwd,
        interval,
        stdout,
        stderr,
    );
}

fn startAndEmit(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    store: *const etiquette_hooks.StateStore,
    session_id: []const u8,
    cwd: []const u8,
    interval: u32,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    std.debug.assert(cwd.len > 0);
    const block = etiquette_hooks.startSession(
        allocator,
        io,
        store,
        etiquette_hooks.harness_agy,
        session_id,
        cwd,
        interval,
        environment,
        stderr,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print(
                "agy SessionStart hook: cannot record session: {s}\n",
                .{@errorName(err)},
            );
            try writeNeutral(allocator, stdout);
            return;
        },
    } orelse {
        try writeNeutral(allocator, stdout);
        return;
    };
    defer allocator.free(block);
    std.debug.assert(block.len > 0);

    try writeInjectSteps(allocator, stdout, block);
}

fn handlePreInvocation(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: HandleOptions,
    event: Event,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const session_id = event.conversationId orelse {
        try stderr.writeAll("agy PreInvocation hook: missing conversationId.\n");
        try writeNeutral(allocator, stdout);
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("agy PreInvocation hook: conversationId is empty or too long.\n");
        try writeNeutral(allocator, stdout);
        return;
    }
    std.debug.assert(session_id.len > 0);

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "agy PreInvocation hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
        try writeNeutral(allocator, stdout);
        return;
    };
    defer store.deinit();

    const snapshot = (try loadCursorSnapshot(&store, session_id, stderr)) orelse {
        try writeNeutral(allocator, stdout);
        return;
    };
    if (!snapshot.active) {
        try writeNeutral(allocator, stdout);
        return;
    }

    const cursor: Cursor = .{
        .offset = snapshot.cursor.offset,
        .records = snapshot.cursor.records,
        .user_inputs = snapshot.cursor.user_inputs,
        .discarding_long_line = snapshot.cursor.discarding_long_line,
    };
    const observed = (try observeTurn(allocator, io, event, cursor, stderr)) orelse {
        try writeNeutral(allocator, stdout);
        return;
    };
    std.debug.assert(observed.cursor.offset >= snapshot.cursor.offset or observed.truncated);
    std.debug.assert(observed.cursor.records >= snapshot.cursor.records or observed.truncated);

    const result = (try recordObservation(&store, session_id, observed, stderr)) orelse {
        try writeNeutral(allocator, stdout);
        return;
    };
    if (result != .reminder) {
        try writeNeutral(allocator, stdout);
        return;
    }

    try writeInjectSteps(allocator, stdout, etiquette.reminder_sentence);
}

fn loadCursorSnapshot(
    store: *const etiquette_hooks.StateStore,
    session_id: []const u8,
    stderr: *std.Io.Writer,
) !?etiquette_hooks.SessionSnapshot {
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    return store.cursorSnapshot(
        etiquette_hooks.harness_agy,
        session_id,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print(
                "agy PreInvocation hook: cannot read session state: {s}\n",
                .{@errorName(err)},
            );
            return null;
        },
    };
}

const ObservedTurn = struct {
    cursor: etiquette_hooks.CursorSnapshot,
    truncated: bool = false,
    new_submission: bool = false,
};

fn observeTurn(
    allocator: std.mem.Allocator,
    io: std.Io,
    event: Event,
    cursor: Cursor,
    stderr: *std.Io.Writer,
) !?ObservedTurn {
    std.debug.assert(event.conversationId != null);
    std.debug.assert(event.conversationId.?.len > 0);
    const observation = observeEventKind(
        allocator,
        io,
        event,
        .pre_invocation,
        cursor,
        stderr,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHookEvent => {
            try stderr.writeAll("agy PreInvocation hook: invalid conversation identity.\n");
            return null;
        },
    };
    const update = observation.transcript orelse return null;
    std.debug.assert(update.cursor.offset >= cursor.offset or update.truncated);
    std.debug.assert(update.cursor.records >= cursor.records or update.truncated);
    return .{
        .cursor = .{
            .offset = update.cursor.offset,
            .records = update.cursor.records,
            .user_inputs = update.cursor.user_inputs,
            .discarding_long_line = update.cursor.discarding_long_line,
        },
        .truncated = update.truncated,
        .new_submission = update.hasNewSubmission(),
    };
}

fn recordObservation(
    store: *const etiquette_hooks.StateStore,
    session_id: []const u8,
    observed: ObservedTurn,
    stderr: *std.Io.Writer,
) !?etiquette_hooks.SubmitResult {
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    var turn_buffer: [32]u8 = undefined;
    var turn_id: ?[]const u8 = null;
    if (observed.new_submission) {
        turn_id = std.fmt.bufPrint(
            &turn_buffer,
            "user-{d}",
            .{observed.cursor.user_inputs},
        ) catch unreachable;
        std.debug.assert(turn_id != null);
    }
    return store.recordAgyObservation(etiquette_hooks.harness_agy, session_id, .{
        .cursor = observed.cursor,
        .truncated = observed.truncated,
        .turn_id = turn_id,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print(
                "agy PreInvocation hook: cannot record observation: {s}\n",
                .{@errorName(err)},
            );
            return null;
        },
    };
}

fn reportAmbiguousCwd(
    stderr: *std.Io.Writer,
    event_name: []const u8,
    resolution: CwdResolution,
) void {
    std.debug.assert(event_name.len > 0);
    std.debug.assert(resolution == .ambiguous);
    stderr.print("agy {s} hook: cannot verify a single workspace ({s}); no etiquette context.\n", .{
        event_name,
        @tagName(resolution.ambiguous.reason),
    }) catch {};
}

fn writeInjectSteps(allocator: std.mem.Allocator, stdout: *std.Io.Writer, text: []const u8) !void {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    const encoded = try injectStepsAlloc(allocator, text);
    defer allocator.free(encoded);
    std.debug.assert(encoded.len > text.len);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

fn writeNeutral(allocator: std.mem.Allocator, stdout: *std.Io.Writer) !void {
    const encoded = try neutralAlloc(allocator);
    defer allocator.free(encoded);
    std.debug.assert(encoded.len == 2);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

fn openFile(io: std.Io, path: []const u8) std.Io.File.OpenError!std.Io.File {
    std.debug.assert(path.len > 0);
    if (std.fs.path.isAbsolute(path)) {
        std.debug.assert(std.fs.path.isAbsolute(path));
        return std.Io.Dir.openFileAbsolute(io, path, .{});
    }
    return std.Io.Dir.cwd().openFile(io, path, .{});
}

fn report(diagnostics: ?*std.Io.Writer, comptime format: []const u8, args: anytype) void {
    std.debug.assert(format.len > 0);
    const writer = diagnostics orelse return;
    writer.print(format, args) catch return;
    writer.flush() catch {};
}

fn reportDiagnostics(writer: ?*std.Io.Writer, message: []const u8) void {
    std.debug.assert(message.len > 0);
    const output = writer orelse return;
    output.writeAll(message) catch return;
    output.flush() catch {};
}
