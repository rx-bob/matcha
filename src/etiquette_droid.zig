const std = @import("std");

const etiquette = @import("etiquette.zig");
const etiquette_hooks = @import("etiquette_hooks.zig");

/// Maximum hook event bytes read from stdin.
pub const max_event_bytes = etiquette_hooks.max_event_bytes;

pub const StartupInterval = etiquette_hooks.StartupInterval;
pub const HandleOptions = etiquette_hooks.HandleOptions;
pub const contextAllocFor = etiquette_hooks.contextAllocFor;

pub const EventKind = enum {
    session_start,
    user_prompt_submit,
    stop,
    unknown,
};

/// Droid hook payload fields. Droid uses snake_case names.
pub const Event = struct {
    session_id: ?[]const u8 = null,
    transcript_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    hook_event_name: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
    source: ?[]const u8 = null,
    previous_session_id: ?[]const u8 = null,
    calling_session_id: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,

    pub fn kind(self: Event) EventKind {
        return kindFromName(self.hook_event_name);
    }
};

pub fn kindFromName(name: ?[]const u8) EventKind {
    const value = name orelse return .unknown;
    if (std.mem.eql(u8, value, "SessionStart")) return .session_start;
    if (std.mem.eql(u8, value, "UserPromptSubmit")) return .user_prompt_submit;
    if (std.mem.eql(u8, value, "Stop")) return .stop;
    return .unknown;
}

pub const EventParseError = std.mem.Allocator.Error || error{InvalidHookEvent};

pub fn parseEvent(allocator: std.mem.Allocator, bytes: []const u8) EventParseError!std.json.Parsed(Event) {
    const parsed = std.json.parseFromSlice(Event, allocator, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHookEvent,
    };
    return parsed;
}

const Source = enum { startup, resumed, clear, compact };

fn sourceFromName(name: []const u8) ?Source {
    if (std.mem.eql(u8, name, "startup")) return .startup;
    if (std.mem.eql(u8, name, "resume")) return .resumed;
    if (std.mem.eql(u8, name, "clear")) return .clear;
    if (std.mem.eql(u8, name, "compact")) return .compact;
    return null;
}

/// Decode one Droid event and write only the Droid JSON response on stdout.
/// Diagnostics go to stderr; neutral events produce no stdout at all.
pub fn handle(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: HandleOptions,
    input: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var parsed = parseEvent(allocator, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHookEvent => {
            try stderr.writeAll("Droid hook: invalid hook event JSON on stdin.\n");
            return;
        },
    };
    defer parsed.deinit();

    if (etiquette_hooks.isManagedChild(environment)) return;

    switch (parsed.value.kind()) {
        .session_start => try handleSessionStart(allocator, io, environment, options, parsed.value, stdout, stderr),
        .user_prompt_submit => try handleUserPromptSubmit(allocator, io, options, parsed.value, stdout, stderr),
        .stop, .unknown => {},
    }
}

fn handleUserPromptSubmit(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: HandleOptions,
    event: Event,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const session_id = event.session_id orelse {
        try stderr.writeAll("Droid UserPromptSubmit hook: missing session_id.\n");
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("Droid UserPromptSubmit hook: session_id is empty or too long.\n");
        return;
    }

    const turn_id = (try turnIdAlloc(allocator, io, event, stderr)) orelse return;
    defer allocator.free(turn_id);

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("Droid UserPromptSubmit hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        return;
    };
    defer store.deinit();

    const result = store.submit(etiquette_hooks.harness_droid, session_id, turn_id) catch |err| switch (err) {
        error.InvalidTurnId => {
            try stderr.writeAll("Droid UserPromptSubmit hook: message_id is empty or too long.\n");
            return;
        },
        else => {
            try stderr.print("Droid UserPromptSubmit hook: cannot record submission: {s}\n", .{@errorName(err)});
            return;
        },
    };
    if (result != .reminder) return;

    const encoded = try etiquette_hooks.contextAllocFor(allocator, "UserPromptSubmit", etiquette.reminder_sentence);
    defer allocator.free(encoded);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

fn turnIdAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    event: Event,
    stderr: *std.Io.Writer,
) !?[]u8 {
    if (event.message_id) |message_id| {
        if (!etiquette_hooks.validTurnId(message_id)) {
            try stderr.writeAll("Droid UserPromptSubmit hook: message_id is empty or too long.\n");
            return null;
        }
        return try allocator.dupe(u8, message_id);
    }

    // Droid may omit message_id. Every submit callback is then a distinct
    // turn, including consecutive callbacks with identical prompt text.
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const random_value = std.mem.readInt(u64, &random_bytes, .big);
    const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
    return try std.fmt.allocPrint(allocator, "noid-{x}-{x:0>16}", .{
        @as(u64, @intCast(@max(0, timestamp))),
        random_value,
    });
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
    const session_id = event.session_id orelse {
        try stderr.writeAll("Droid SessionStart hook: missing session_id.\n");
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("Droid SessionStart hook: session_id is empty or too long.\n");
        return;
    }
    const cwd = event.cwd orelse {
        try stderr.writeAll("Droid SessionStart hook: missing cwd.\n");
        return;
    };
    if (cwd.len == 0) {
        try stderr.writeAll("Droid SessionStart hook: cwd is empty.\n");
        return;
    }
    const source = sourceFromName(event.source orelse {
        try stderr.writeAll("Droid SessionStart hook: missing source.\n");
        return;
    }) orelse {
        try stderr.print("Droid SessionStart hook: unsupported source: {s}\n", .{event.source.?});
        return;
    };

    var previous_id = event.previous_session_id;
    if (previous_id) |value| {
        if (!etiquette_hooks.validSessionId(value)) {
            try stderr.writeAll("Droid SessionStart hook: ignoring invalid previous_session_id.\n");
            previous_id = null;
        }
    }

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("Droid SessionStart hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        return;
    };
    defer store.deinit();

    const present_before = store.hasSession(etiquette_hooks.harness_droid, session_id) catch |err| {
        try stderr.print("Droid SessionStart hook: cannot inspect session: {s}\n", .{@errorName(err)});
        return;
    };

    var inherited = false;
    if (!present_before) {
        if (previous_id) |value| {
            if (!std.mem.eql(u8, value, session_id)) {
                const carry = store.carryOver(etiquette_hooks.harness_droid, value, session_id, cwd) catch |err| {
                    try stderr.print("Droid SessionStart hook: cannot carry session state: {s}\n", .{@errorName(err)});
                    return;
                };
                inherited = carry == .carried;
            }
        }
    }

    const present_after = if (inherited)
        true
    else
        store.hasSession(etiquette_hooks.harness_droid, session_id) catch |err| {
            try stderr.print("Droid SessionStart hook: cannot inspect session: {s}\n", .{@errorName(err)});
            return;
        };

    switch (source) {
        .startup, .clear => {
            if (present_before) return;
            if (inherited) {
                try emitExistingBlock(allocator, io, cwd, stdout, stderr);
                return;
            }
            // A concurrent activation may have won after the first check.
            if (present_after) return;
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
        .resumed => {
            // Resume keeps the existing conversation position and does not
            // duplicate rules that are already in context.
            if (present_before or inherited or present_after) return;
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
        .compact => {
            // Compaction replaces detailed context, so attach the rules again
            // while preserving the pinned interval and submission position.
            if (present_after) {
                try emitExistingBlock(allocator, io, cwd, stdout, stderr);
                return;
            }
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
    }
}

fn startAndEmit(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: HandleOptions,
    session_id: []const u8,
    cwd: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const interval = options.startup_interval.get() catch |err| interval: {
        try stderr.print("Droid SessionStart hook: cannot read reminder interval: {s}; using {d}.\n", .{
            @errorName(err),
            etiquette.default_reminder_every,
        });
        break :interval etiquette.default_reminder_every;
    };

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("Droid SessionStart hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        return;
    };
    defer store.deinit();

    const block = etiquette_hooks.startSession(
        allocator,
        io,
        &store,
        etiquette_hooks.harness_droid,
        session_id,
        cwd,
        interval,
        environment,
        stderr,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print("Droid SessionStart hook: cannot record session: {s}\n", .{@errorName(err)});
            return;
        },
    } orelse return;
    defer allocator.free(block);
    try emitBlock(allocator, block, stdout);
}

fn emitExistingBlock(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const block = etiquette.loadBlock(allocator, io, cwd, stderr) catch |err| {
        try stderr.print("Droid SessionStart hook: cannot load etiquette: {s}\n", .{@errorName(err)});
        return;
    } orelse return;
    defer allocator.free(block);
    try emitBlock(allocator, block, stdout);
}

fn emitBlock(allocator: std.mem.Allocator, block: []const u8, stdout: *std.Io.Writer) !void {
    const encoded = try etiquette_hooks.contextAllocFor(allocator, "SessionStart", block);
    defer allocator.free(encoded);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

const TestInterval = struct {
    fn get(_: *anyopaque) anyerror!u32 {
        return etiquette.default_reminder_every;
    }
};

const TestRun = struct {
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn deinit(self: *TestRun) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }
};

fn runHook(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    input: []const u8,
) !TestRun {
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    errdefer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    errdefer stderr.deinit();
    var dummy: u8 = 0;
    try handle(
        allocator,
        io,
        environment,
        .{
            .state_root = state_root,
            .startup_interval = .{ .context = &dummy, .getFn = TestInterval.get },
        },
        input,
        &stdout.writer,
        &stderr.writer,
    );
    return .{ .stdout = stdout, .stderr = stderr };
}

const Paths = struct {
    repo: [:0]u8,
    relative_root: []u8,
    project: []u8,
    empty_project: []u8,
    state_root: []u8,

    fn init(allocator: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !Paths {
        try tmp.dir.createDirPath(io, "project with spaces/etiquette");
        try tmp.dir.createDirPath(io, "empty project");
        try tmp.dir.writeFile(io, .{
            .sub_path = "project with spaces/etiquette/10-rules.md",
            .data = "Follow the project rules.\n",
        });
        const repo = try std.process.currentPathAlloc(io, allocator);
        errdefer allocator.free(repo[0 .. repo.len + 1]);
        const relative_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        errdefer allocator.free(relative_root);
        const project = try std.fs.path.join(allocator, &.{ repo, relative_root, "project with spaces" });
        errdefer allocator.free(project);
        const empty_project = try std.fs.path.join(allocator, &.{ repo, relative_root, "empty project" });
        errdefer allocator.free(empty_project);
        const state_root = try std.fs.path.join(allocator, &.{ repo, relative_root, "state" });
        errdefer allocator.free(state_root);
        return .{
            .repo = repo,
            .relative_root = relative_root,
            .project = project,
            .empty_project = empty_project,
            .state_root = state_root,
        };
    }

    fn deinit(self: *Paths, allocator: std.mem.Allocator) void {
        allocator.free(self.repo[0 .. self.repo.len + 1]);
        allocator.free(self.relative_root);
        allocator.free(self.project);
        allocator.free(self.empty_project);
        allocator.free(self.state_root);
    }
};

const SessionFixture = struct {
    session_id: []const u8,
    transcript_path: []const u8 = "/tmp/droid-session.jsonl",
    cwd: []const u8,
    permission_mode: []const u8 = "auto-low",
    hook_event_name: []const u8 = "SessionStart",
    source: []const u8,
    previous_session_id: ?[]const u8 = null,
    calling_session_id: ?[]const u8 = null,
};

fn sessionEvent(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    cwd: []const u8,
    source: []const u8,
    previous_session_id: ?[]const u8,
    calling_session_id: ?[]const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, SessionFixture{
        .session_id = session_id,
        .cwd = cwd,
        .source = source,
        .previous_session_id = previous_session_id,
        .calling_session_id = calling_session_id,
    }, .{});
}

const PromptFixture = struct {
    session_id: []const u8,
    transcript_path: []const u8 = "/tmp/droid-session.jsonl",
    cwd: []const u8,
    permission_mode: []const u8 = "auto-low",
    hook_event_name: []const u8 = "UserPromptSubmit",
    message_id: ?[]const u8 = null,
    prompt: []const u8,
    has_images: bool = false,
};

fn promptEvent(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    cwd: []const u8,
    message_id: ?[]const u8,
    prompt: []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, PromptFixture{
        .session_id = session_id,
        .cwd = cwd,
        .message_id = message_id,
        .prompt = prompt,
    }, .{});
}

fn readState(
    allocator: std.mem.Allocator,
    io: std.Io,
    state_root: []const u8,
    session_id: []const u8,
) !std.json.Parsed(etiquette_hooks.SessionState) {
    const file_path = try etiquette_hooks.statePathAlloc(allocator, state_root, etiquette_hooks.harness_droid, session_id);
    defer allocator.free(file_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024));
    defer allocator.free(bytes);
    return std.json.parseFromSlice(etiquette_hooks.SessionState, allocator, bytes, .{ .allocate = .alloc_always });
}

fn readStateBytes(allocator: std.mem.Allocator, io: std.Io, state_root: []const u8, session_id: []const u8) ![]u8 {
    const file_path = try etiquette_hooks.statePathAlloc(allocator, state_root, etiquette_hooks.harness_droid, session_id);
    defer allocator.free(file_path);
    return std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024));
}

test "parses Droid SessionStart fixture with identity transitions" {
    const a = std.testing.allocator;
    var parsed = try parseEvent(a,
        \\{"session_id":"session-next","transcript_path":"/tmp/droid.jsonl","cwd":"/tmp/project with spaces","permission_mode":"auto-low","hook_event_name":"SessionStart","source":"clear","previous_session_id":"session-parent","calling_session_id":null,"unknown_field":true}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(EventKind.session_start, parsed.value.kind());
    try std.testing.expectEqualStrings("clear", parsed.value.source.?);
    try std.testing.expectEqualStrings("session-parent", parsed.value.previous_session_id.?);
    try std.testing.expectEqualStrings("/tmp/project with spaces", parsed.value.cwd.?);
}

test "Droid SessionStart envelope preserves escaped block" {
    const a = std.testing.allocator;
    const encoded = try etiquette_hooks.contextAllocFor(a, "SessionStart", "line one\nquote \" slash \\");
    defer a.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    const output = parsed.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", output.get("hookEventName").?.string);
    try std.testing.expectEqualStrings("line one\nquote \" slash \\", output.get("additionalContext").?.string);
}

test "Droid startup emits once while resume and compaction preserve position" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try Paths.init(a, io, &tmp);
    defer paths.deinit(a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const startup = try sessionEvent(a, "session-parent", paths.project, "startup", null, null);
    defer a.free(startup);
    var first = try runHook(a, io, &env, paths.state_root, startup);
    defer first.deinit();
    try std.testing.expect(first.stdout.written().len > 0);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Follow the project rules.") != null);

    var store = try etiquette_hooks.StateStore.init(a, io, paths.state_root);
    defer store.deinit();
    try std.testing.expectEqual(etiquette_hooks.SubmitResult.none, try store.submit(etiquette_hooks.harness_droid, "session-parent", "turn-1"));
    try std.testing.expectEqual(etiquette_hooks.SubmitResult.none, try store.submit(etiquette_hooks.harness_droid, "session-parent", "turn-2"));
    try std.testing.expectEqual(etiquette_hooks.SubmitResult.none, try store.submit(etiquette_hooks.harness_droid, "session-parent", "turn-3"));

    const before_resume = try readStateBytes(a, io, paths.state_root, "session-parent");
    defer a.free(before_resume);
    const resume_event = try sessionEvent(a, "session-parent", paths.project, "resume", null, null);
    defer a.free(resume_event);
    var resumed = try runHook(a, io, &env, paths.state_root, resume_event);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const after_resume = try readStateBytes(a, io, paths.state_root, "session-parent");
    defer a.free(after_resume);
    try std.testing.expectEqualStrings(before_resume, after_resume);

    const compact_event = try sessionEvent(a, "session-parent", paths.project, "compact", null, null);
    defer a.free(compact_event);
    var compacted = try runHook(a, io, &env, paths.state_root, compact_event);
    defer compacted.deinit();
    try std.testing.expect(compacted.stdout.written().len > 0);
    const after_compact = try readStateBytes(a, io, paths.state_root, "session-parent");
    defer a.free(after_compact);
    try std.testing.expectEqualStrings(before_resume, after_compact);

    var state = try readState(a, io, paths.state_root, "session-parent");
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 3), state.value.submissions);
    try std.testing.expectEqualStrings("turn-3", state.value.last_turn_id.?);
}

test "Droid replacement and child identities keep independent counters" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try Paths.init(a, io, &tmp);
    defer paths.deinit(a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const startup = try sessionEvent(a, "session-parent", paths.project, "startup", null, null);
    defer a.free(startup);
    var first = try runHook(a, io, &env, paths.state_root, startup);
    defer first.deinit();
    try std.testing.expect(first.stdout.written().len > 0);

    var store = try etiquette_hooks.StateStore.init(a, io, paths.state_root);
    defer store.deinit();
    try std.testing.expectEqual(etiquette_hooks.SubmitResult.none, try store.submit(etiquette_hooks.harness_droid, "session-parent", "turn-1"));
    try std.testing.expectEqual(etiquette_hooks.SubmitResult.none, try store.submit(etiquette_hooks.harness_droid, "session-parent", "turn-2"));
    try std.testing.expectEqual(etiquette_hooks.SubmitResult.none, try store.submit(etiquette_hooks.harness_droid, "session-parent", "turn-3"));
    const parent_before = try readStateBytes(a, io, paths.state_root, "session-parent");
    defer a.free(parent_before);

    const clear_event = try sessionEvent(a, "session-next", paths.project, "clear", "session-parent", null);
    defer a.free(clear_event);
    var cleared = try runHook(a, io, &env, paths.state_root, clear_event);
    defer cleared.deinit();
    try std.testing.expect(cleared.stdout.written().len > 0);

    var next = try readState(a, io, paths.state_root, "session-next");
    defer next.deinit();
    try std.testing.expectEqual(@as(u32, 3), next.value.submissions);
    try std.testing.expectEqualStrings("turn-3", next.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 5), next.value.interval);
    const parent_after = try readStateBytes(a, io, paths.state_root, "session-parent");
    defer a.free(parent_after);
    try std.testing.expectEqualStrings(parent_before, parent_after);

    const child_event = try sessionEvent(a, "session-child", paths.project, "startup", null, "session-parent");
    defer a.free(child_event);
    var child = try runHook(a, io, &env, paths.state_root, child_event);
    defer child.deinit();
    try std.testing.expect(child.stdout.written().len > 0);
    var child_state = try readState(a, io, paths.state_root, "session-child");
    defer child_state.deinit();
    try std.testing.expectEqual(@as(u32, 0), child_state.value.submissions);
    try std.testing.expect(child_state.value.last_turn_id == null);
    const parent_after_child = try readStateBytes(a, io, paths.state_root, "session-parent");
    defer a.free(parent_after_child);
    try std.testing.expectEqualStrings(parent_before, parent_after_child);
}

test "parses versioned Droid UserPromptSubmit fixtures with and without message_id" {
    const a = std.testing.allocator;

    var with_id = try parseEvent(a, @embedFile("../tests/fixtures/etiquette/droid_user_prompt_submit_v1.json"));
    defer with_id.deinit();
    try std.testing.expectEqual(EventKind.user_prompt_submit, with_id.value.kind());
    try std.testing.expectEqualStrings("message-6", with_id.value.message_id.?);
    try std.testing.expectEqualStrings("repeat this prompt", with_id.value.prompt.?);

    var without_id = try parseEvent(a, @embedFile("../tests/fixtures/etiquette/droid_user_prompt_submit_no_id_v1.json"));
    defer without_id.deinit();
    try std.testing.expectEqual(EventKind.user_prompt_submit, without_id.value.kind());
    try std.testing.expect(without_id.value.message_id == null);
    try std.testing.expectEqualStrings("same text every time", without_id.value.prompt.?);
}

test "Droid direct submits count callbacks and emit reminders" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try Paths.init(a, io, &tmp);
    defer paths.deinit(a);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    var store = try etiquette_hooks.StateStore.init(a, io, paths.state_root);
    defer store.deinit();
    try std.testing.expect(try store.activate(etiquette_hooks.harness_droid, "session-submit", paths.project, 2));

    const events = struct {
        fn prompt(allocator: std.mem.Allocator, cwd: []const u8, message_id: ?[]const u8) ![]u8 {
            return promptEvent(allocator, "session-submit", cwd, message_id, "same text every time");
        }

        fn tool(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) ![]u8 {
            const Fixture = struct {
                session_id: []const u8 = "session-submit",
                transcript_path: []const u8 = "/tmp/droid-session.jsonl",
                cwd: []const u8,
                permission_mode: []const u8 = "auto-low",
                hook_event_name: []const u8,
                tool_execution_count: u32 = 2,
                stop_hook_active: bool = false,
                task_name: []const u8 = "task",
            };
            return std.json.Stringify.valueAlloc(allocator, Fixture{
                .cwd = cwd,
                .hook_event_name = name,
            }, .{});
        }
    };

    const first = try events.prompt(a, paths.project, "message-1");
    defer a.free(first);
    var first_run = try runHook(a, io, &env, paths.state_root, first);
    defer first_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), first_run.stdout.written().len);

    const second = try events.prompt(a, paths.project, "message-2");
    defer a.free(second);
    var second_run = try runHook(a, io, &env, paths.state_root, second);
    defer second_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), second_run.stdout.written().len);

    const third = try events.prompt(a, paths.project, "message-3");
    defer a.free(third);
    var third_run = try runHook(a, io, &env, paths.state_root, third);
    defer third_run.deinit();
    try expectPromptReminder(a, &third_run);

    const replay = try events.prompt(a, paths.project, "message-3");
    defer a.free(replay);
    var replay_run = try runHook(a, io, &env, paths.state_root, replay);
    defer replay_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), replay_run.stdout.written().len);
    try std.testing.expectEqual(@as(usize, 0), replay_run.stderr.written().len);

    const fourth = try events.prompt(a, paths.project, null);
    defer a.free(fourth);
    var fourth_run = try runHook(a, io, &env, paths.state_root, fourth);
    defer fourth_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), fourth_run.stdout.written().len);

    const fifth = try events.prompt(a, paths.project, null);
    defer a.free(fifth);
    var fifth_run = try runHook(a, io, &env, paths.state_root, fifth);
    defer fifth_run.deinit();
    try expectPromptReminder(a, &fifth_run);

    const before_tool = try readStateBytes(a, io, paths.state_root, "session-submit");
    defer a.free(before_tool);
    for ([_][]const u8{ "Stop", "PreToolUse", "SubagentStop" }) |name| {
        const tool_event = try events.tool(a, paths.project, name);
        defer a.free(tool_event);
        var tool_run = try runHook(a, io, &env, paths.state_root, tool_event);
        defer tool_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), tool_run.stdout.written().len);
        try std.testing.expectEqual(@as(usize, 0), tool_run.stderr.written().len);
    }
    const after_tool = try readStateBytes(a, io, paths.state_root, "session-submit");
    defer a.free(after_tool);
    try std.testing.expectEqualStrings(before_tool, after_tool);

    const resume_event = try sessionEvent(a, "session-submit", paths.project, "resume", null, null);
    defer a.free(resume_event);
    var resumed = try runHook(a, io, &env, paths.state_root, resume_event);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const after_resume = try readStateBytes(a, io, paths.state_root, "session-submit");
    defer a.free(after_resume);
    try std.testing.expectEqualStrings(before_tool, after_resume);

    const sixth = try events.prompt(a, paths.project, null);
    defer a.free(sixth);
    var sixth_run = try runHook(a, io, &env, paths.state_root, sixth);
    defer sixth_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), sixth_run.stdout.written().len);

    const seventh = try events.prompt(a, paths.project, null);
    defer a.free(seventh);
    var seventh_run = try runHook(a, io, &env, paths.state_root, seventh);
    defer seventh_run.deinit();
    try expectPromptReminder(a, &seventh_run);

    const after_seventh = try readStateBytes(a, io, paths.state_root, "session-submit");
    defer a.free(after_seventh);

    var state = try readState(a, io, paths.state_root, "session-submit");
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 7), state.value.submissions);
    try std.testing.expectEqual(@as(u32, 2), state.value.interval);

    const invalid_id = try events.prompt(a, paths.project, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx");
    defer a.free(invalid_id);
    var invalid = try runHook(a, io, &env, paths.state_root, invalid_id);
    defer invalid.deinit();
    try std.testing.expectEqual(@as(usize, 0), invalid.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, invalid.stderr.written(), "message_id") != null);

    const unknown = try promptEvent(a, "session-unknown", paths.project, null, "same text every time");
    defer a.free(unknown);
    var unknown_run = try runHook(a, io, &env, paths.state_root, unknown);
    defer unknown_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), unknown_run.stdout.written().len);
    const unknown_path = try etiquette_hooks.statePathAlloc(a, paths.state_root, etiquette_hooks.harness_droid, "session-unknown");
    defer a.free(unknown_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, unknown_path, .{}));

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed = try promptEvent(a, "session-submit", paths.project, null, "same text every time");
    defer a.free(managed);
    var managed_run = try runHook(a, io, &managed_env, paths.state_root, managed);
    defer managed_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed_run.stdout.written().len);
    const final_state = try readStateBytes(a, io, paths.state_root, "session-submit");
    defer a.free(final_state);
    try std.testing.expectEqualStrings(after_seventh, final_state);
}

fn expectPromptReminder(allocator: std.mem.Allocator, run: *TestRun) !void {
    try std.testing.expect(run.stdout.written().len > 0);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, run.stdout.written(), .{});
    defer parsed.deinit();
    const output = parsed.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("UserPromptSubmit", output.get("hookEventName").?.string);
    try std.testing.expectEqualStrings(etiquette.reminder_sentence, output.get("additionalContext").?.string);
}

test "Droid managed unrelated and ignored events stay neutral" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try Paths.init(a, io, &tmp);
    defer paths.deinit(a);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_event = try sessionEvent(a, "session-managed", paths.project, "startup", null, null);
    defer a.free(managed_event);
    var managed = try runHook(a, io, &managed_env, paths.state_root, managed_event);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_path = try etiquette_hooks.statePathAlloc(a, paths.state_root, etiquette_hooks.harness_droid, "session-managed");
    defer a.free(managed_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, managed_path, .{}));

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");
    const unrelated = try sessionEvent(a, "session-empty", paths.empty_project, "startup", null, null);
    defer a.free(unrelated);
    var empty = try runHook(a, io, &env, paths.state_root, unrelated);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.stdout.written().len);

    const stop_event =
        \\{"session_id":"session-stop","transcript_path":"/tmp/droid.jsonl","cwd":"/tmp/project","permission_mode":"auto-low","hook_event_name":"Stop","stop_hook_active":false,"tool_execution_count":2,"elapsed_time":10}
    ;
    var stopped = try runHook(a, io, &env, paths.state_root, stop_event);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);
    try std.testing.expectEqual(@as(usize, 0), stopped.stderr.written().len);

    var malformed = try runHook(a, io, &env, paths.state_root, "{");
    defer malformed.deinit();
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event") != null);
}
