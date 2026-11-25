const std = @import("std");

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

const SessionStartOutput = struct {
    hookSpecificOutput: HookSpecificOutput,
};

pub fn contextAlloc(allocator: std.mem.Allocator, block: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, SessionStartOutput{
        .hookSpecificOutput = .{
            .hookEventName = "SessionStart",
            .additionalContext = block,
        },
    }, .{});
}

/// Decode one Codex event, activate startup context once, and write only the
/// Codex JSON response on stdout. Diagnostics go to stderr; neutral events
/// produce no stdout at all, which Codex treats as a successful no-op.
pub fn handle(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: ?[]const u8,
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

    if (parsed.value.kind() != .session_start) return;
    if (etiquette_hooks.isManagedChild(environment)) return;

    const session_id = parsed.value.session_id orelse {
        try stderr.writeAll("Codex SessionStart hook: missing session_id.\n");
        return;
    };
    if (!etiquette_hooks.validSessionId(session_id)) {
        try stderr.writeAll("Codex SessionStart hook: session_id is empty or too long.\n");
        return;
    }
    const cwd = parsed.value.cwd orelse {
        try stderr.writeAll("Codex SessionStart hook: missing cwd.\n");
        return;
    };
    if (cwd.len == 0) {
        try stderr.writeAll("Codex SessionStart hook: cwd is empty.\n");
        return;
    }

    var store = etiquette_hooks.StateStore.init(allocator, io, state_root) catch |err| {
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

test "malformed events are rejected" {
    try std.testing.expectError(error.InvalidHookEvent, parseEvent(std.testing.allocator, "{"));
    try std.testing.expectError(error.InvalidHookEvent, parseEvent(std.testing.allocator, "[]"));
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
