const std = @import("std");

const etiquette = @import("etiquette.zig");
const etiquette_hooks = @import("etiquette_hooks.zig");

/// Maximum hook event bytes read from stdin.
pub const max_event_bytes: usize = etiquette_hooks.max_event_bytes;

pub const StartupInterval = etiquette_hooks.StartupInterval;
pub const HandleOptions = etiquette_hooks.HandleOptions;

/// Maximum transcript bytes inspected by a single scan.
pub const max_scan_bytes: usize = 1024 * 1024;

/// Maximum length of one transcript JSONL record.
pub const max_line_bytes: usize = 1024 * 1024;

/// Evidence recorded against Antigravity CLI 1.5.17 (`agy --version`).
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

/// Hook payload fields observed on stdin. Antigravity CLI uses camelCase.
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
        return kindFromName(self.hookEventName);
    }

    pub fn transcriptPathOrNull(self: Event) ?[]const u8 {
        const path = self.transcriptPath orelse return null;
        return if (path.len == 0) null else path;
    }

    pub fn workspacePathList(self: Event) []const []const u8 {
        return self.workspacePaths orelse &.{};
    }
};

pub fn kindFromName(name: ?[]const u8) EventKind {
    const value = name orelse return .unknown;
    if (std.mem.eql(u8, value, "SessionStart")) return .session_start;
    if (std.mem.eql(u8, value, "PreInvocation")) return .pre_invocation;
    if (std.mem.eql(u8, value, "PostInvocation")) return .post_invocation;
    if (std.mem.eql(u8, value, "PreToolUse")) return .pre_tool_use;
    if (std.mem.eql(u8, value, "PostToolUse")) return .post_tool_use;
    if (std.mem.eql(u8, value, "Stop")) return .stop;
    return .unknown;
}

/// Map the subcommand registered in `~/.gemini/config/hooks.json` to an event
/// kind. The registered command identifies the event when a payload omits
/// `hookEventName`; it also lets one executable serve several events.
pub fn kindFromCommandName(name: []const u8) ?EventKind {
    if (std.mem.eql(u8, name, "session-start")) return .session_start;
    if (std.mem.eql(u8, name, "pre-invocation")) return .pre_invocation;
    return null;
}

/// Documented Antigravity CLI injection envelope. Only `systemMessage` steps
/// are emitted; `ephemeralMessage` is deprecated upstream.
pub const SystemMessage = struct {
    systemMessage: []const u8,
};

pub const InjectStep = struct {
    systemMessage: SystemMessage,
};

pub const InjectOutput = struct {
    injectSteps: []const InjectStep,
};

/// Serialize literal instruction text as the documented `injectSteps` object.
pub fn injectStepsAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, InjectOutput{
        .injectSteps = &.{.{ .systemMessage = .{ .systemMessage = text } }},
    }, .{});
}

/// Neutral response. Antigravity CLI expects an object, so this is `{}` rather
/// than empty stdout.
pub fn neutralAlloc(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "{}");
}

pub const EventParseError = std.mem.Allocator.Error || error{InvalidHookEvent};

pub fn parseEvent(allocator: std.mem.Allocator, bytes: []const u8) EventParseError!std.json.Parsed(Event) {
    var parsed = std.json.parseFromSlice(Event, allocator, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHookEvent,
    };
    errdefer parsed.deinit();
    if (parsed.value.conversationId == null or parsed.value.conversationId.?.len == 0)
        return error.InvalidHookEvent;
    return parsed;
}

/// Cursor persisted per conversation. `offset` is the byte position directly
/// after the last fully parsed transcript line; `records` counts complete
/// records this cursor has scanned and is only a fallback for records without
/// `step_index`; `user_inputs` counts `USER_EXPLICIT`/`USER_INPUT` records
/// consumed so far. `discarding_long_line` skips the remainder of an oversized
/// record without buffering it.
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
        return self.new_user_submissions > 0;
    }
};

/// Scan only bytes appended past `cursor.offset`. Incomplete final lines are
/// left for the next scan. `first_relevant_record` is the zero-based transcript
/// record index where the current user turn starts, normally
/// `initialNumSteps - 1`. Older records are counted for bookkeeping but never
/// reported as a new submission, so a fresh cursor on a resumed conversation
/// does not replay its history. A truncation or rotation resets the cursor and
/// re-baselines without reporting a new submission. Oversized records are
/// discarded up to their newline so turn detection recovers.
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

    var file = openFile(io, transcript_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .status = .missing, .cursor = cursor },
        else => {
            report(diagnostics, "agy etiquette: cannot open transcript {s}: {s}\n", .{ transcript_path, @errorName(err) });
            return .{ .status = .read_failed, .cursor = cursor };
        },
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| {
        report(diagnostics, "agy etiquette: cannot stat transcript {s}: {s}\n", .{ transcript_path, @errorName(err) });
        return .{ .status = .read_failed, .cursor = cursor };
    };
    if (stat.kind != .file) {
        report(diagnostics, "agy etiquette: transcript is not a regular file: {s}\n", .{transcript_path});
        return .{ .status = .read_failed, .cursor = cursor };
    }

    var active = cursor;
    var truncated = false;
    if (stat.size < active.offset) {
        // Rotation or truncation: reconcile from the beginning of the new file.
        active = .{};
        truncated = true;
    }
    if (stat.size == active.offset) return .{ .status = .unchanged, .cursor = active, .truncated = truncated };

    const remaining = stat.size - active.offset;
    const to_read: usize = @intCast(@min(remaining, max_scan_bytes));
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    reader.seekTo(active.offset) catch |err| {
        report(diagnostics, "agy etiquette: cannot seek transcript {s}: {s}\n", .{ transcript_path, @errorName(err) });
        return .{ .status = .read_failed, .cursor = cursor };
    };
    const bytes = reader.interface.readAllocAll(allocator, to_read) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        report(diagnostics, "agy etiquette: cannot read transcript {s}: {s}\n", .{ transcript_path, @errorName(err) });
        return .{ .status = .read_failed, .cursor = cursor };
    };
    defer allocator.free(bytes);

    var consumed: usize = 0;
    var records_added: u64 = 0;
    var total_users: u64 = 0;
    var turn_users: u64 = 0;
    var status: TranscriptStatus = .scanned;

    scan: while (true) {
        if (active.discarding_long_line) {
            if (std.mem.indexOfScalarPos(u8, bytes, consumed, '\n')) |newline| {
                consumed = newline + 1;
                records_added +|= 1;
                active.discarding_long_line = false;
                status = .scanned;
                continue :scan;
            }
            consumed = bytes.len;
            status = .line_too_long;
            break :scan;
        }

        const newline = std.mem.indexOfScalarPos(u8, bytes, consumed, '\n') orelse {
            const partial_len = bytes.len - consumed;
            if (partial_len >= max_line_bytes) {
                // The record already exceeds the maximum accepted line size.
                // Drop what is buffered and keep skipping to its newline.
                report(diagnostics, "agy etiquette: transcript record exceeds {d} bytes at {s}:{d}\n", .{
                    max_line_bytes,
                    transcript_path,
                    active.offset + consumed,
                });
                active.discarding_long_line = true;
                consumed = bytes.len;
                status = .line_too_long;
            }
            break :scan;
        };

        const line = bytes[consumed..newline];
        consumed = newline + 1;
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue :scan;

        const record_index_fallback = active.records +| records_added;
        records_added +|= 1;
        const record = try readRecord(allocator, line, diagnostics) orelse continue :scan;
        const record_index = record.step_index orelse record_index_fallback;
        if (record.is_user_input) {
            total_users +|= 1;
            if (record_index >= first_relevant_record) turn_users +|= 1;
        }
    }

    active.offset +|= consumed;
    active.records +|= records_added;
    if (truncated) {
        // Recount only what the new file currently contains.
        active.user_inputs = total_users;
        turn_users = 0;
    } else {
        active.user_inputs +|= total_users;
    }
    return .{
        .status = if (consumed == 0 and status == .scanned) .unchanged else status,
        .cursor = active,
        .new_user_submissions = turn_users,
        .truncated = truncated,
    };
}

const RecordInfo = struct {
    step_index: ?u64 = null,
    is_user_input: bool = false,
};

/// Parse the fields that identify a user turn. Returns null for a malformed
/// line after reporting it. `step_index` is authoritative; the positional
/// fallback only covers records that omit it.
fn readRecord(allocator: std.mem.Allocator, line: []const u8, diagnostics: ?*std.Io.Writer) std.mem.Allocator.Error!?RecordInfo {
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
            report(diagnostics, "agy etiquette: skipping malformed transcript line: {s}\n", .{@errorName(err)});
            return null;
        },
    };
    defer parsed.deinit();
    const source = parsed.value.source orelse return .{ .step_index = parsed.value.step_index };
    const record_type = parsed.value.type orelse return .{ .step_index = parsed.value.step_index };
    return .{
        .step_index = parsed.value.step_index,
        .is_user_input = std.mem.eql(u8, source, "USER_EXPLICIT") and std.mem.eql(u8, record_type, "USER_INPUT"),
    };
}

pub const CwdResolution = union(enum) {
    resolved: []const u8,
    ambiguous: Ambiguity,

    pub const Ambiguity = struct {
        reason: Reason,
        workspace_paths: []const []const u8,
        hook_cwd: ?[]const u8,

        pub const Reason = enum { no_workspaces, multiple_workspaces, workspace_not_absolute, cwd_mismatch, cwd_not_absolute };
    };

    pub fn path(self: CwdResolution) ?[]const u8 {
        return switch (self) {
            .resolved => |value| value,
            .ambiguous => null,
        };
    }
};

/// Resolve the agent's launch cwd from the hook payload.
///
/// Observed on 1.5.17: `cwd` is the active workspace, `workspacePaths` is
/// sorted, and the hook process itself runs from the directory containing
/// `hooks.json` (for example `<project>/.agents`). With two or more mounts the
/// payload carries no verified launch-directory signal, so it is declined
/// rather than combining rules from unrelated workspaces. A duplicated single
/// mount resolves as one; aliased paths (for example `/tmp` and
/// `/private/tmp`) compare through the filesystem when possible.
pub fn resolveAgentCwd(io: std.Io, event: Event) CwdResolution {
    const workspaces = event.workspacePathList();
    if (workspaces.len == 0)
        return .{ .ambiguous = .{ .reason = .no_workspaces, .workspace_paths = workspaces, .hook_cwd = event.cwd } };

    const workspace = workspaces[0];
    if (!std.fs.path.isAbsolute(workspace))
        return .{ .ambiguous = .{ .reason = .workspace_not_absolute, .workspace_paths = workspaces, .hook_cwd = event.cwd } };
    for (workspaces[1..]) |other| {
        if (!samePath(io, workspace, other))
            return .{ .ambiguous = .{ .reason = .multiple_workspaces, .workspace_paths = workspaces, .hook_cwd = event.cwd } };
    }

    if (event.cwd) |hook_cwd| {
        if (!std.fs.path.isAbsolute(hook_cwd))
            return .{ .ambiguous = .{ .reason = .cwd_not_absolute, .workspace_paths = workspaces, .hook_cwd = event.cwd } };
        if (!samePath(io, hook_cwd, workspace))
            return .{ .ambiguous = .{ .reason = .cwd_mismatch, .workspace_paths = workspaces, .hook_cwd = event.cwd } };
    }
    return .{ .resolved = workspace };
}

fn samePath(io: std.Io, left: []const u8, right: []const u8) bool {
    const trimmed_left = trimTrailingSeparators(left);
    const trimmed_right = trimTrailingSeparators(right);
    if (std.mem.eql(u8, trimmed_left, trimmed_right)) return true;
    if (!std.fs.path.isAbsolute(trimmed_left) or !std.fs.path.isAbsolute(trimmed_right)) return false;

    var left_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var right_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const canonical_left = canonicalPath(io, trimmed_left, &left_buffer) orelse return false;
    const canonical_right = canonicalPath(io, trimmed_right, &right_buffer) orelse return false;
    return std.mem.eql(u8, canonical_left, canonical_right);
}

fn canonicalPath(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    const length = std.Io.Dir.realPathFileAbsolute(io, path, buffer) catch return null;
    return buffer[0..length];
}

fn trimTrailingSeparators(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    return path[0..end];
}

pub const Observation = struct {
    kind: EventKind,
    conversation_id: []const u8,
    cwd: CwdResolution,
    transcript: ?TranscriptUpdate = null,

    pub fn agentCwd(self: Observation) ?[]const u8 {
        return self.cwd.path();
    }

    pub fn newUserSubmission(self: Observation) bool {
        const update = self.transcript orelse return false;
        return update.hasNewSubmission();
    }
};

/// Observe one parsed hook event. Only `PreInvocation` advances the transcript
/// cursor; startup and other lifecycle events carry no submission decision.
/// The returned slices borrow from `event`, so it must outlive the observation.
pub fn observeEvent(
    allocator: std.mem.Allocator,
    io: std.Io,
    event: Event,
    cursor: Cursor,
    diagnostics: ?*std.Io.Writer,
) EventParseError!Observation {
    return observeEventKind(allocator, io, event, event.kind(), cursor, diagnostics);
}

/// Like `observeEvent`, but with the event kind supplied by the registered hook
/// command. Antigravity CLI includes `hookEventName` in 1.5.17; this keeps the
/// adapter usable if a supported version omits it.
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

    var transcript: ?TranscriptUpdate = null;
    if (kind == .pre_invocation) {
        if (event.transcriptPathOrNull()) |path| {
            const first_relevant_record: u64 = if (event.initialNumSteps) |steps| if (steps > 0) steps - 1 else 0 else 0;
            transcript = try scanTranscript(allocator, io, path, cursor, first_relevant_record, diagnostics);
        } else {
            reportDiagnostics(diagnostics, "agy etiquette: PreInvocation without transcriptPath; no user-turn boundary available\n");
            transcript = .{ .status = .missing, .cursor = cursor };
        }
    }
    return .{
        .kind = kind,
        .conversation_id = conversation_id,
        .cwd = resolveAgentCwd(io, event),
        .transcript = transcript,
    };
}

/// Decode one Antigravity CLI event and write its documented JSON response.
///
/// `kind` comes from the registered hook command and is authoritative when
/// known; the payload's `hookEventName` is the fallback. Managed Matcha
/// children and lifecycle events other than startup and pre-invocation emit
/// `{}` immediately. Diagnostics go to stderr, never into the response.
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
        .session_start => try handleSessionStart(allocator, io, environment, options, parsed.value, stdout, stderr),
        .pre_invocation => try handlePreInvocation(allocator, io, options, parsed.value, stdout, stderr),
        .post_invocation, .pre_tool_use, .post_tool_use, .stop, .unknown => try writeNeutral(allocator, stdout),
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
    const resolution = resolveAgentCwd(io, event);
    const cwd = resolution.path() orelse {
        reportAmbiguousCwd(stderr, "SessionStart", resolution);
        try writeNeutral(allocator, stdout);
        return;
    };

    const interval = options.startup_interval.get() catch |err| interval: {
        try stderr.print("agy SessionStart hook: cannot read reminder interval: {s}; using {d}.\n", .{
            @errorName(err),
            etiquette.default_reminder_every,
        });
        break :interval etiquette.default_reminder_every;
    };

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("agy SessionStart hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        try writeNeutral(allocator, stdout);
        return;
    };
    defer store.deinit();

    const block = etiquette_hooks.startSession(
        allocator,
        io,
        &store,
        etiquette_hooks.harness_agy,
        session_id,
        cwd,
        interval,
        environment,
        stderr,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print("agy SessionStart hook: cannot record session: {s}\n", .{@errorName(err)});
            try writeNeutral(allocator, stdout);
            return;
        },
    } orelse {
        try writeNeutral(allocator, stdout);
        return;
    };
    defer allocator.free(block);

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

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("agy PreInvocation hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        try writeNeutral(allocator, stdout);
        return;
    };
    defer store.deinit();

    const snapshot = store.cursorSnapshot(etiquette_hooks.harness_agy, session_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print("agy PreInvocation hook: cannot read session state: {s}\n", .{@errorName(err)});
            try writeNeutral(allocator, stdout);
            return;
        },
    } orelse {
        // The session never opted in, or startup declined its workspace.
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
    const observation = observeEventKind(allocator, io, event, .pre_invocation, cursor, stderr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHookEvent => {
            try stderr.writeAll("agy PreInvocation hook: invalid conversation identity.\n");
            try writeNeutral(allocator, stdout);
            return;
        },
    };
    const update = observation.transcript orelse {
        try writeNeutral(allocator, stdout);
        return;
    };

    var turn_buffer: [32]u8 = undefined;
    var turn_id: ?[]const u8 = null;
    if (update.hasNewSubmission()) {
        turn_id = std.fmt.bufPrint(&turn_buffer, "user-{d}", .{update.cursor.user_inputs}) catch unreachable;
    }

    const result = store.recordAgyObservation(etiquette_hooks.harness_agy, session_id, .{
        .cursor = .{
            .offset = update.cursor.offset,
            .records = update.cursor.records,
            .user_inputs = update.cursor.user_inputs,
            .discarding_long_line = update.cursor.discarding_long_line,
        },
        .truncated = update.truncated,
        .turn_id = turn_id,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print("agy PreInvocation hook: cannot record observation: {s}\n", .{@errorName(err)});
            try writeNeutral(allocator, stdout);
            return;
        },
    };
    if (result != .reminder) {
        try writeNeutral(allocator, stdout);
        return;
    }

    try writeInjectSteps(allocator, stdout, etiquette.reminder_sentence);
}

fn reportAmbiguousCwd(stderr: *std.Io.Writer, event_name: []const u8, resolution: CwdResolution) void {
    stderr.print("agy {s} hook: cannot verify a single workspace ({s}); no etiquette context.\n", .{
        event_name,
        @tagName(resolution.ambiguous.reason),
    }) catch {};
}

fn writeInjectSteps(allocator: std.mem.Allocator, stdout: *std.Io.Writer, text: []const u8) !void {
    const encoded = try injectStepsAlloc(allocator, text);
    defer allocator.free(encoded);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

fn writeNeutral(allocator: std.mem.Allocator, stdout: *std.Io.Writer) !void {
    const encoded = try neutralAlloc(allocator);
    defer allocator.free(encoded);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

fn openFile(io: std.Io, path: []const u8) std.Io.File.OpenError!std.Io.File {
    if (std.fs.path.isAbsolute(path))
        return std.Io.Dir.openFileAbsolute(io, path, .{});
    return std.Io.Dir.cwd().openFile(io, path, .{});
}

fn report(diagnostics: ?*std.Io.Writer, comptime format: []const u8, args: anytype) void {
    const writer = diagnostics orelse return;
    writer.print(format, args) catch return;
    writer.flush() catch {};
}

fn reportDiagnostics(writer: ?*std.Io.Writer, message: []const u8) void {
    const output = writer orelse return;
    output.writeAll(message) catch return;
    output.flush() catch {};
}

test "parses observed hook payload fields" {
    const allocator = std.testing.allocator;
    var parsed = try parseEvent(allocator,
        \\{"conversationId":"conv-1","hookEventName":"PreInvocation","cwd":"/work/project","workspacePaths":["/work/project"],"transcriptPath":"/work/transcript.jsonl","invocationNum":0,"initialNumSteps":1,"lastUserInput":"synthetic","modelName":"model"}
    );
    defer parsed.deinit();
    const event = parsed.value;
    try std.testing.expectEqual(EventKind.pre_invocation, event.kind());
    try std.testing.expectEqualStrings("conv-1", event.conversationId.?);
    try std.testing.expectEqual(@as(u64, 0), event.invocationNum.?);
    try std.testing.expectEqual(@as(usize, 1), event.workspacePathList().len);
    try std.testing.expectError(error.InvalidHookEvent, parseEvent(allocator, "not json"));
}

test "registered command can supply the hook kind when the payload omits it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/override.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "override.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });
    const hook_bytes = try std.fmt.allocPrint(
        allocator,
        "{{\"conversationId\":\"conv-1\",\"cwd\":\"/work/project\",\"workspacePaths\":[\"/work/project\"],\"transcriptPath\":\"{s}\"}}",
        .{path},
    );
    defer allocator.free(hook_bytes);
    var hook = try parseEvent(allocator, hook_bytes);
    defer hook.deinit();
    const event = hook.value;
    try std.testing.expectEqual(EventKind.unknown, event.kind());
    const observation = try observeEventKind(allocator, io, event, .pre_invocation, .{}, null);
    try std.testing.expectEqual(EventKind.pre_invocation, observation.kind);
    try std.testing.expectEqual(@as(u64, 1), observation.transcript.?.new_user_submissions);
}

test "resolves a single workspace and declines ambiguous mounts" {
    const io = std.testing.io;
    const single = Event{ .conversationId = "c", .cwd = "/work/project", .workspacePaths = &.{"/work/project/"} };
    const resolved = resolveAgentCwd(io, single);
    try std.testing.expectEqualStrings("/work/project/", resolved.path().?);

    const no_cwd = Event{ .conversationId = "c", .workspacePaths = &.{"/work/project"} };
    try std.testing.expectEqualStrings("/work/project", resolveAgentCwd(io, no_cwd).path().?);

    const duplicate = Event{ .conversationId = "c", .cwd = "/work/project", .workspacePaths = &.{ "/work/project", "/work/project/" } };
    try std.testing.expectEqualStrings("/work/project", resolveAgentCwd(io, duplicate).path().?);

    const mismatch = Event{ .conversationId = "c", .cwd = "/work/other", .workspacePaths = &.{"/work/project"} };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.cwd_mismatch, resolveAgentCwd(io, mismatch).ambiguous.reason);

    const subdirectory = Event{ .conversationId = "c", .cwd = "/work/project/sub", .workspacePaths = &.{"/work/project"} };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.cwd_mismatch, resolveAgentCwd(io, subdirectory).ambiguous.reason);

    const relative_cwd = Event{ .conversationId = "c", .cwd = "project", .workspacePaths = &.{"/work/project"} };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.cwd_not_absolute, resolveAgentCwd(io, relative_cwd).ambiguous.reason);

    const relative_workspace = Event{ .conversationId = "c", .cwd = "project", .workspacePaths = &.{"project"} };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.workspace_not_absolute, resolveAgentCwd(io, relative_workspace).ambiguous.reason);

    const multiple = Event{ .conversationId = "c", .cwd = "/work/other", .workspacePaths = &.{ "/work/other", "/work/project" } };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.multiple_workspaces, resolveAgentCwd(io, multiple).ambiguous.reason);

    const missing = Event{ .conversationId = "c" };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.no_workspaces, resolveAgentCwd(io, missing).ambiguous.reason);

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (canonicalPath(io, "/private/tmp", &buffer) != null) {
        try std.testing.expect(samePath(io, "/tmp", "/private/tmp"));
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    try tmp.dir.createDir(io, "sub", .default_dir);
    const sub = try std.fs.path.join(std.testing.allocator, &.{ root, "sub" });
    defer std.testing.allocator.free(sub);
    const real_subdirectory = Event{ .conversationId = "c", .cwd = sub, .workspacePaths = &.{root} };
    try std.testing.expectEqual(CwdResolution.Ambiguity.Reason.cwd_mismatch, resolveAgentCwd(io, real_subdirectory).ambiguous.reason);
}

test "scan counts one submission across repeated invocations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/transcript.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "transcript.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"synthetic one"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"synthetic answer"}
        \\{"step_index":2,"source":"MODEL","type":"GENERIC","status":"ERROR","content":"synthetic tool error"}
        \\
        ,
    });
    var cursor: Cursor = .{};
    const first = try scanTranscript(allocator, io, path, cursor, 0, null);
    try std.testing.expectEqual(@as(u64, 1), first.new_user_submissions);
    try std.testing.expectEqual(TranscriptStatus.scanned, first.status);
    cursor = first.cursor;

    const second = try scanTranscript(allocator, io, path, cursor, 0, null);
    try std.testing.expectEqual(@as(u64, 0), second.new_user_submissions);
    try std.testing.expectEqual(TranscriptStatus.unchanged, second.status);
    cursor = second.cursor;

    try tmp.dir.writeFile(io, .{
        .sub_path = "transcript.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"synthetic one"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"synthetic answer"}
        \\{"step_index":2,"source":"MODEL","type":"GENERIC","status":"ERROR","content":"synthetic tool error"}
        \\{"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"synthetic two"}
        \\
        ,
    });
    const third = try scanTranscript(allocator, io, path, cursor, 0, null);
    try std.testing.expectEqual(@as(u64, 1), third.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 2), third.cursor.user_inputs);
}

test "resumed history is baselined by initialNumSteps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/resumed.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    const history =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\{"step_index":2,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE"}
        \\{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE"}
        \\{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\{"step_index":6,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":7,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\{"step_index":8,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "resumed.jsonl", .data = history });
    const first = try scanTranscript(allocator, io, path, .{}, 8, null);
    try std.testing.expectEqual(@as(u64, 1), first.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 4), first.cursor.user_inputs);
    try std.testing.expectEqual(@as(u64, 9), first.cursor.records);

    try tmp.dir.writeFile(io, .{
        .sub_path = "resumed.jsonl",
        .data = history ++ "{\"step_index\":9,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\"}\n",
    });
    const second = try scanTranscript(allocator, io, path, first.cursor, 9, null);
    try std.testing.expectEqual(@as(u64, 0), second.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 4), second.cursor.user_inputs);
}

test "oversized transcript record is skipped and turn detection recovers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/long.jsonl", .{tmp.sub_path});
    defer allocator.free(path);

    const user_line = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n";
    const next_user = "{\"step_index\":2,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n";
    const padding = try allocator.alloc(u8, max_line_bytes + 64);
    defer allocator.free(padding);
    @memset(padding, 'a');
    const huge = try std.mem.concat(allocator, u8, &.{
        "{\"step_index\":1,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"content\":\"",
        padding,
        "\"}\n",
    });
    defer allocator.free(huge);
    const content = try std.mem.concat(allocator, u8, &.{ user_line, huge, next_user });
    defer allocator.free(content);
    try tmp.dir.writeFile(io, .{ .sub_path = "long.jsonl", .data = content });

    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();

    var cursor: Cursor = .{};
    const first = try scanTranscript(allocator, io, path, cursor, 0, &diagnostics.writer);
    try std.testing.expectEqual(@as(u64, 1), first.new_user_submissions);
    cursor = first.cursor;

    const second = try scanTranscript(allocator, io, path, cursor, 0, &diagnostics.writer);
    try std.testing.expectEqual(@as(u64, 0), second.new_user_submissions);
    try std.testing.expectEqual(TranscriptStatus.line_too_long, second.status);
    try std.testing.expect(second.cursor.discarding_long_line);
    cursor = second.cursor;

    const third = try scanTranscript(allocator, io, path, cursor, 0, &diagnostics.writer);
    try std.testing.expectEqual(@as(u64, 1), third.new_user_submissions);
    try std.testing.expectEqual(TranscriptStatus.scanned, third.status);
    try std.testing.expect(!third.cursor.discarding_long_line);
    try std.testing.expectEqual(@as(u64, 3), third.cursor.records);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "exceeds") != null);
}

test "long transcript reaches a turn beyond the scan window" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/long-history.jsonl", .{tmp.sub_path});
    defer allocator.free(path);

    var filler_buffer: [6000]u8 = undefined;
    @memset(&filler_buffer, 'x');
    const filler = filler_buffer[0..];
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    for (0..200) |index| {
        const line = try std.fmt.allocPrint(allocator, "{{\"step_index\":{d},\"source\":\"MODEL\",\"type\":\"GENERIC\",\"status\":\"DONE\",\"content\":\"{s}\"}}\n", .{ index, filler });
        defer allocator.free(line);
        try content.appendSlice(allocator, line);
    }
    try content.appendSlice(allocator, "{\"step_index\":200,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "long-history.jsonl", .data = content.items });

    const first = try scanTranscript(allocator, io, path, .{}, 200, null);
    try std.testing.expectEqual(@as(u64, 0), first.new_user_submissions);
    try std.testing.expect(first.cursor.offset < content.items.len);

    const second = try scanTranscript(allocator, io, path, first.cursor, 200, null);
    try std.testing.expectEqual(@as(u64, 1), second.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 1), second.cursor.user_inputs);
}

test "malformed transcript record is skipped with a diagnostic" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/malformed.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "malformed.jsonl",
        .data =
        \\{not json}
        \\{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    const update = try scanTranscript(allocator, io, path, .{}, 0, &diagnostics.writer);
    try std.testing.expectEqual(@as(u64, 1), update.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 1), update.cursor.user_inputs);
    try std.testing.expectEqual(@as(u64, 2), update.cursor.records);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "malformed") != null);
}

test "non-regular transcript is reported and leaves the cursor unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(path);
    const cursor: Cursor = .{ .offset = 5, .records = 1, .user_inputs = 1 };
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    const update = try scanTranscript(allocator, io, path, cursor, 0, &diagnostics.writer);
    try std.testing.expectEqual(TranscriptStatus.read_failed, update.status);
    try std.testing.expectEqual(cursor.offset, update.cursor.offset);
    try std.testing.expectEqual(cursor.records, update.cursor.records);
    try std.testing.expectEqual(@as(u64, 0), update.new_user_submissions);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "not a regular file") != null);
}

test "incomplete final line waits for its newline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/partial.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    const first_line = "{\"step_index\":0,\"source\":\"USER_EXPLICIT\",\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n";
    const partial = "{\"step_index\":1,\"source\":\"USER_EXP";
    try tmp.dir.writeFile(io, .{ .sub_path = "partial.jsonl", .data = first_line ++ partial });
    const first = try scanTranscript(allocator, io, path, .{}, 0, null);
    try std.testing.expectEqual(@as(u64, 1), first.new_user_submissions);
    try std.testing.expectEqual(@as(u64, first_line.len), first.cursor.offset);
    try std.testing.expectEqual(@as(u64, 1), first.cursor.user_inputs);

    try tmp.dir.writeFile(io, .{ .sub_path = "partial.jsonl", .data = first_line ++ partial ++ "LICIT\",\"type\":\"USER_INPUT\",\"status\":\"DONE\"}\n" });
    const second = try scanTranscript(allocator, io, path, first.cursor, 0, null);
    try std.testing.expectEqual(@as(u64, 1), second.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 2), second.cursor.user_inputs);
}

test "missing transcript leaves the cursor unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/absent.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    const cursor: Cursor = .{ .offset = 12, .user_inputs = 3 };
    const update = try scanTranscript(allocator, io, path, cursor, 0, null);
    try std.testing.expectEqual(TranscriptStatus.missing, update.status);
    try std.testing.expectEqual(cursor.offset, update.cursor.offset);
    try std.testing.expectEqual(cursor.user_inputs, update.cursor.user_inputs);
    try std.testing.expectEqual(@as(u64, 0), update.new_user_submissions);
}

test "truncation re-baselines without reporting a boundary" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/rotated.jsonl", .{tmp.sub_path});
    defer allocator.free(path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "rotated.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });
    const stale: Cursor = .{ .offset = 999, .user_inputs = 7 };
    const update = try scanTranscript(allocator, io, path, stale, 0, null);
    try std.testing.expect(update.truncated);
    try std.testing.expectEqual(@as(u64, 0), update.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 1), update.cursor.user_inputs);

    try tmp.dir.writeFile(io, .{
        .sub_path = "rotated.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":100,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });
    const next = try scanTranscript(allocator, io, path, update.cursor, 100, null);
    try std.testing.expectEqual(@as(u64, 1), next.new_user_submissions);
    try std.testing.expectEqual(@as(u64, 2), next.cursor.user_inputs);
}

const FixtureExpect = struct {
    kind: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    agentCwd: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    newSubmissions: ?u64 = null,
    totalSubmissions: ?u64 = null,
    transcriptStatus: ?[]const u8 = null,
};

const FixtureStep = struct {
    type: []const u8,
    case: ?[]const u8 = null,
    hook: ?[]const u8 = null,
    append: ?[]const u8 = null,
    deleteTranscript: bool = false,
    expect: ?FixtureExpect = null,
};

const CaseState = struct {
    cursor: Cursor = .{},
    case_key: []u8,
    name: []u8,
    path: []u8,
    content: std.ArrayList(u8) = .empty,

    fn init(allocator: std.mem.Allocator, root: []const u8, case_name: []const u8) !CaseState {
        const case_key = try allocator.dupe(u8, case_name);
        errdefer allocator.free(case_key);
        const name = try std.fmt.allocPrint(allocator, "{s}.jsonl", .{case_name});
        errdefer allocator.free(name);
        return .{
            .case_key = case_key,
            .name = name,
            .path = try std.fs.path.join(allocator, &.{ root, name }),
        };
    }

    fn deinit(self: *CaseState, allocator: std.mem.Allocator) void {
        allocator.free(self.case_key);
        allocator.free(self.name);
        allocator.free(self.path);
        self.content.deinit(allocator);
    }
};

test "replays the sanitized 1.5.17 agy hook and transcript fixture" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/etiquette/agy.jsonl", allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(fixture);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = try allocator.dupe(u8, root_buffer[0..root_len]);
    defer allocator.free(root);

    var states = std.StringHashMap(CaseState).init(allocator);
    defer {
        var iterator = states.valueIterator();
        while (iterator.next()) |state| state.deinit(allocator);
        states.deinit();
    }

    var saw_meta = false;
    var saw_step = false;
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();

    var line_iterator = std.mem.splitScalar(u8, fixture, '\n');
    while (line_iterator.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var step_arena = std.heap.ArenaAllocator.init(allocator);
        defer step_arena.deinit();
        const step_allocator = step_arena.allocator();
        var parsed = std.json.parseFromSlice(FixtureStep, step_allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.panic("invalid agy fixture line ({s}): {s}", .{ @errorName(err), line });
        };
        defer parsed.deinit();
        const step = parsed.value;
        if (std.mem.eql(u8, step.type, "meta")) {
            var meta = std.json.parseFromSlice(std.json.Value, step_allocator, line, .{}) catch |err| {
                std.debug.panic("invalid agy fixture meta ({s}): {s}", .{ @errorName(err), line });
            };
            defer meta.deinit();
            const object = meta.value.object;
            try std.testing.expectEqualStrings(observed_cli_version, object.get("cliVersion").?.string);
            const observed = object.get("observed").?.object;
            for ([_][]const u8{
                "hookEvents",
                "hookEventNameField",
                "transcriptPathFile",
                "userSubmissionRecord",
                "hookProcessCwd",
                "payloadCwd",
                "workspacePathsOrder",
                "transcriptAtFirstPreInvocation",
                "resumedConversation",
                "resumeBaseline",
                "sessionStartPayload",
            }) |key| try std.testing.expect(observed.get(key) != null);
            const fallbacks = object.get("fallbacks").?.object;
            for ([_][]const u8{
                "multipleWorkspaces",
                "missingTranscript",
                "incompleteFinalLine",
                "truncatedTranscript",
                "malformedLine",
                "lineTooLong",
                "resumeWithoutCursor",
            }) |key| try std.testing.expect(fallbacks.get(key) != null);
            saw_meta = true;
            continue;
        }
        try std.testing.expectEqualStrings("step", step.type);
        const case_name = step.case.?;
        if (!states.contains(case_name)) {
            var new_state = try CaseState.init(allocator, root, case_name);
            errdefer new_state.deinit(allocator);
            try states.put(new_state.case_key, new_state);
        }
        const case = states.getPtr(case_name).?;
        if (step.append) |append| {
            try case.content.appendSlice(allocator, append);
            try tmp.dir.writeFile(io, .{ .sub_path = case.name, .data = case.content.items });
        }
        if (step.deleteTranscript) tmp.dir.deleteFile(io, case.name) catch {};

        const hook_bytes = try std.mem.replaceOwned(u8, step_allocator, step.hook.?, "{{TRANSCRIPT}}", case.path);
        var hook = parseEvent(step_allocator, hook_bytes) catch |err| {
            std.debug.panic("hook parse failed for case {s}: {s}", .{ case_name, @errorName(err) });
        };
        defer hook.deinit();
        const observation = observeEvent(step_allocator, io, hook.value, case.cursor, &diagnostics.writer) catch |err| {
            std.debug.panic("observe failed for case {s}: {s}", .{ case_name, @errorName(err) });
        };
        if (observation.transcript) |update| case.cursor = update.cursor;
        if (step.expect) |expected| try expectObservation(expected, observation);
        saw_step = true;
    }
    try std.testing.expect(saw_meta);
    try std.testing.expect(saw_step);
    try std.testing.expectEqualStrings("", diagnostics.written());
}

fn expectObservation(expected: FixtureExpect, observation: Observation) !void {
    if (expected.kind) |kind| try std.testing.expectEqualStrings(kind, @tagName(observation.kind));
    if (expected.cwd) |cwd_kind| {
        switch (observation.cwd) {
            .resolved => |path| {
                try std.testing.expectEqualStrings("resolved", cwd_kind);
                if (expected.agentCwd) |agent_cwd| try std.testing.expectEqualStrings(agent_cwd, path);
            },
            .ambiguous => |ambiguity| {
                try std.testing.expectEqualStrings("ambiguous", cwd_kind);
                if (expected.reason) |reason| try std.testing.expectEqualStrings(reason, @tagName(ambiguity.reason));
            },
        }
    }
    const submissions = if (observation.transcript) |update| update.new_user_submissions else 0;
    if (expected.newSubmissions) |value| try std.testing.expectEqual(value, submissions);
    if (expected.totalSubmissions) |value| {
        const total = if (observation.transcript) |update| update.cursor.user_inputs else 0;
        try std.testing.expectEqual(value, total);
    }
    if (expected.transcriptStatus) |status| {
        try std.testing.expect(observation.transcript != null);
        try std.testing.expectEqualStrings(status, @tagName(observation.transcript.?.status));
    }
}

test "injectSteps envelope and neutral response match the documented shape" {
    const a = std.testing.allocator;
    const encoded = try injectStepsAlloc(a, etiquette.reminder_sentence);
    defer a.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"injectSteps\":[{\"systemMessage\":{\"systemMessage\":\"Continue following all project rules in etiquette/ for this session.\"}}]}",
        encoded,
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const steps = parsed.value.object.get("injectSteps").?.array;
    try std.testing.expectEqual(@as(usize, 1), steps.items.len);
    try std.testing.expectEqualStrings(
        etiquette.reminder_sentence,
        steps.items[0].object.get("systemMessage").?.object.get("systemMessage").?.string,
    );

    const neutral = try neutralAlloc(a);
    defer a.free(neutral);
    try std.testing.expectEqualStrings("{}", neutral);
}

test "registered agy command names identify the hook kind" {
    try std.testing.expectEqual(EventKind.session_start, kindFromCommandName("session-start").?);
    try std.testing.expectEqual(EventKind.pre_invocation, kindFromCommandName("pre-invocation").?);
    try std.testing.expect(kindFromCommandName("stop") == null);
    try std.testing.expect(kindFromCommandName("") == null);
}

const TestInterval = struct {
    value: u32,

    fn get(context: *anyopaque) anyerror!u32 {
        const self: *TestInterval = @ptrCast(@alignCast(context));
        return self.value;
    }
};

test "managed child and unrelated lifecycle events stay neutral" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);

    var interval = TestInterval{ .value = 2 };
    const options: HandleOptions = .{
        .state_root = state_root,
        .startup_interval = .{ .context = &interval, .getFn = TestInterval.get },
    };

    var managed = std.process.Environ.Map.init(a);
    defer managed.deinit();
    try managed.put("MATCHA_LOOP_ID", "loop-managed");

    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();

    // The managed child yields before parsing, so even malformed input is neutral.
    try handle(a, io, &managed, options, .session_start, "{", &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n", stdout.written());
    try std.testing.expectEqual(@as(usize, 0), stderr.written().len);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, state_root, .{}),
    );

    var direct = std.process.Environ.Map.init(a);
    defer direct.deinit();
    const stop_event =
        \\{"conversationId":"conversation-stop","hookEventName":"Stop","cwd":"/work/project","workspacePaths":["/work/project"],"executionNum":1}
    ;
    try handle(a, io, &direct, options, .stop, stop_event, &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n{}\n", stdout.written());
    try std.testing.expectEqual(@as(usize, 0), stderr.written().len);
    const state_path = try etiquette_hooks.statePathAlloc(a, state_root, etiquette_hooks.harness_agy, "conversation-stop");
    defer a.free(state_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, state_path, .{}));
}

test "agy startup and pre-invocation deliver through the handler" {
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
    const transcript = try std.fs.path.join(a, &.{ project, "transcript.jsonl" });
    defer a.free(transcript);

    var interval = TestInterval{ .value = 2 };
    const options: HandleOptions = .{
        .state_root = state_root,
        .startup_interval = .{ .context = &interval, .getFn = TestInterval.get },
    };
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();

    const startup = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-delivery","hookEventName":"SessionStart","cwd":"{s}","workspacePaths":["{s}"],"transcriptPath":"{s}"}}
    , .{ project, project, transcript });
    defer a.free(startup);

    var stdout: std.Io.Writer.Allocating = .init(a);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();

    try handle(a, io, &environment, options, .session_start, startup, &stdout.writer, &stderr.writer);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "Follow project rules.") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "\"injectSteps\"") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.written().len);

    // A repeated startup keeps a single activation and emits nothing.
    const before_repeat = stdout.written().len;
    try handle(a, io, &environment, options, .session_start, startup, &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n", stdout.written()[before_repeat..]);

    const first_turn = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-delivery","hookEventName":"PreInvocation","cwd":"{s}","workspacePaths":["{s}"],"transcriptPath":"{s}","invocationNum":0,"initialNumSteps":1,"lastUserInput":"synthetic"}}
    , .{ project, project, transcript });
    defer a.free(first_turn);
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/transcript.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });

    const before_first = stdout.written().len;
    try handle(a, io, &environment, options, .pre_invocation, first_turn, &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n", stdout.written()[before_first..]);

    // A tool-only invocation in the same user turn stays neutral.
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/transcript.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\
        ,
    });
    const tool_turn = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-delivery","hookEventName":"PreInvocation","cwd":"{s}","workspacePaths":["{s}"],"transcriptPath":"{s}","invocationNum":1,"initialNumSteps":3}}
    , .{ project, project, transcript });
    defer a.free(tool_turn);
    const before_tool = stdout.written().len;
    try handle(a, io, &environment, options, .pre_invocation, tool_turn, &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n", stdout.written()[before_tool..]);

    // Submissions two and three at interval two: only the third carries a reminder.
    const second_turn = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-delivery","hookEventName":"PreInvocation","cwd":"{s}","workspacePaths":["{s}"],"transcriptPath":"{s}","invocationNum":2,"initialNumSteps":3}}
    , .{ project, project, transcript });
    defer a.free(second_turn);
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/transcript.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });
    const before_second = stdout.written().len;
    try handle(a, io, &environment, options, .pre_invocation, second_turn, &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n", stdout.written()[before_second..]);

    const third_turn = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-delivery","hookEventName":"PreInvocation","cwd":"{s}","workspacePaths":["{s}"],"transcriptPath":"{s}","invocationNum":3,"initialNumSteps":5}}
    , .{ project, project, transcript });
    defer a.free(third_turn);
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/transcript.jsonl",
        .data =
        \\{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE"}
        \\{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE"}
        \\
        ,
    });
    const before_third = stdout.written().len;
    try handle(a, io, &environment, options, .pre_invocation, third_turn, &stdout.writer, &stderr.writer);
    const third_output = stdout.written()[before_third..];
    try std.testing.expect(std.mem.indexOf(u8, third_output, "\"injectSteps\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, third_output, etiquette.reminder_sentence) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, third_output, etiquette.reminder_sentence));

    // Replaying the same invocation never emits twice.
    const before_replay = stdout.written().len;
    try handle(a, io, &environment, options, .pre_invocation, third_turn, &stdout.writer, &stderr.writer);
    try std.testing.expectEqualStrings("{}\n", stdout.written()[before_replay..]);
    try std.testing.expectEqual(@as(usize, 0), stderr.written().len);
}
