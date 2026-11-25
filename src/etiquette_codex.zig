const std = @import("std");

const etiquette = @import("etiquette.zig");
const etiquette_hooks = @import("etiquette_hooks.zig");

/// Maximum hook event bytes read from stdin.
pub const max_event_bytes: usize = 1024 * 1024;

pub const EventKind = enum {
    session_start,
    user_prompt_submit,
    stop,
    unknown,
};

/// Codex hook payload fields. Codex uses snake_case names.
pub const Event = struct {
    session_id: ?[]const u8 = null,
    transcript_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    hook_event_name: ?[]const u8 = null,
    model: ?[]const u8 = null,
    source: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    prompt: ?[]const u8 = null,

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

const HookSpecificOutput = struct {
    hookEventName: []const u8,
    additionalContext: []const u8,
};

const HookOutput = struct {
    hookSpecificOutput: HookSpecificOutput,
};

/// Supplies the user's reminder interval only when a session activates.
/// Prompt turns read the interval already pinned in the session record.
pub const StartupInterval = struct {
    context: *anyopaque,
    getFn: *const fn (*anyopaque) anyerror!u32,

    pub fn get(self: StartupInterval) anyerror!u32 {
        return self.getFn(self.context);
    }
};

pub const HandleOptions = struct {
    state_root: ?[]const u8 = null,
    startup_interval: StartupInterval,
};

pub fn contextAllocFor(allocator: std.mem.Allocator, event_name: []const u8, block: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, HookOutput{
        .hookSpecificOutput = .{
            .hookEventName = event_name,
            .additionalContext = block,
        },
    }, .{});
}

pub fn contextAlloc(allocator: std.mem.Allocator, block: []const u8) ![]u8 {
    return contextAllocFor(allocator, "SessionStart", block);
}

/// Decode one Codex event, activate startup context once, count distinct user
/// prompts, and write only the Codex JSON response on stdout. Diagnostics go
/// to stderr; neutral events produce no stdout at all.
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
            try stderr.writeAll("Codex hook: invalid hook event JSON on stdin.\n");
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
        try stderr.writeAll("Codex SessionStart hook: missing session_id.\n");
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("Codex SessionStart hook: session_id is empty or too long.\n");
        return;
    }
    const cwd = event.cwd orelse {
        try stderr.writeAll("Codex SessionStart hook: missing cwd.\n");
        return;
    };
    if (cwd.len == 0) {
        try stderr.writeAll("Codex SessionStart hook: cwd is empty.\n");
        return;
    }

    const interval = options.startup_interval.get() catch |err| interval: {
        try stderr.print("Codex SessionStart hook: cannot read reminder interval: {s}; using {d}.\n", .{
            @errorName(err),
            etiquette.default_reminder_every,
        });
        break :interval etiquette.default_reminder_every;
    };

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("Codex SessionStart hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        return;
    };
    defer store.deinit();

    const block = etiquette_hooks.startSession(
        allocator,
        io,
        &store,
        etiquette_hooks.harness_codex,
        session_id,
        cwd,
        interval,
        environment,
        stderr,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try stderr.print("Codex SessionStart hook: cannot record session: {s}\n", .{@errorName(err)});
            return;
        },
    } orelse return;
    defer allocator.free(block);

    const encoded = try contextAlloc(allocator, block);
    defer allocator.free(encoded);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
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
        try stderr.writeAll("Codex UserPromptSubmit hook: missing session_id.\n");
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("Codex UserPromptSubmit hook: session_id is empty or too long.\n");
        return;
    }
    const turn_id = event.turn_id orelse {
        try stderr.writeAll("Codex UserPromptSubmit hook: missing turn_id.\n");
        return;
    };
    if (!etiquette_hooks.validTurnId(turn_id)) {
        try stderr.writeAll("Codex UserPromptSubmit hook: turn_id is empty or too long.\n");
        return;
    }

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print("Codex UserPromptSubmit hook: cannot resolve state directory: {s}\n", .{@errorName(err)});
        return;
    };
    defer store.deinit();

    const result = store.submit(etiquette_hooks.harness_codex, session_id, turn_id) catch |err| switch (err) {
        error.InvalidTurnId => {
            try stderr.writeAll("Codex UserPromptSubmit hook: turn_id is empty or too long.\n");
            return;
        },
        else => {
            try stderr.print("Codex UserPromptSubmit hook: cannot record submission: {s}\n", .{@errorName(err)});
            return;
        },
    };
    if (result != .reminder) return;

    const encoded = try contextAllocFor(allocator, "UserPromptSubmit", etiquette.reminder_sentence);
    defer allocator.free(encoded);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}

test "parses documented SessionStart fixture and ignores unknown fields" {
    const a = std.testing.allocator;
    var parsed = try parseEvent(a,
        \\{"session_id":"0193f1e2","transcript_path":null,"cwd":"/tmp/project with spaces","hook_event_name":"SessionStart","model":"gpt-5","source":"startup","permission_mode":"default","future_field":true}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(EventKind.session_start, parsed.value.kind());
    try std.testing.expectEqualStrings("0193f1e2", parsed.value.session_id.?);
    try std.testing.expectEqualStrings("/tmp/project with spaces", parsed.value.cwd.?);
    try std.testing.expectEqualStrings("startup", parsed.value.source.?);
}

test "parses documented UserPromptSubmit fixture" {
    const a = std.testing.allocator;
    var parsed = try parseEvent(a,
        \\{"session_id":"0193f1e2","transcript_path":"/tmp/transcript.jsonl","cwd":"/tmp/project","hook_event_name":"UserPromptSubmit","model":"gpt-5","turn_id":"turn-6","prompt":"repeat this prompt","permission_mode":"default"}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(EventKind.user_prompt_submit, parsed.value.kind());
    try std.testing.expectEqualStrings("turn-6", parsed.value.turn_id.?);
    try std.testing.expectEqualStrings("repeat this prompt", parsed.value.prompt.?);
}

test "malformed events are rejected" {
    try std.testing.expectError(error.InvalidHookEvent, parseEvent(std.testing.allocator, "{"));
    try std.testing.expectError(error.InvalidHookEvent, parseEvent(std.testing.allocator, "[]"));
}

test "UserPromptSubmit envelope names its own event" {
    const a = std.testing.allocator;
    const encoded = try contextAllocFor(a, "UserPromptSubmit", etiquette.reminder_sentence);
    defer a.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("UserPromptSubmit", parsed.value.object.get("hookSpecificOutput").?.object.get("hookEventName").?.string);
    try std.testing.expectEqualStrings(etiquette.reminder_sentence, parsed.value.object.get("hookSpecificOutput").?.object.get("additionalContext").?.string);
}

const TestInterval = struct {
    fn get(_: *anyopaque) anyerror!u32 {
        return etiquette.default_reminder_every;
    }
};

test "UserPromptSubmit without turn_id stays neutral and reports once" {
    const a = std.testing.allocator;
    var dummy: u8 = 0;
    var stdout = std.Io.Writer.Allocating.init(a);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(a);
    defer stderr.deinit();
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();

    const input = "{\"session_id\":\"session-one\",\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hello\"}";
    try handle(
        a,
        std.testing.io,
        &environment,
        .{ .startup_interval = .{ .context = &dummy, .getFn = TestInterval.get } },
        input,
        &stdout.writer,
        &stderr.writer,
    );

    try std.testing.expectEqual(@as(usize, 0), stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "turn_id") != null);
}

test "SessionStart JSON envelope preserves escaped context" {
    const a = std.testing.allocator;
    const encoded = try contextAlloc(a, "line one\nquote \" and \\ slash");
    defer a.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("SessionStart", parsed.value.object.get("hookSpecificOutput").?.object.get("hookEventName").?.string);
    try std.testing.expectEqualStrings("line one\nquote \" and \\ slash", parsed.value.object.get("hookSpecificOutput").?.object.get("additionalContext").?.string);
}
