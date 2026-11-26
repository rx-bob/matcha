const std = @import("std");

pub const etiquette = @import("etiquette.zig");
const etiquette_hooks = @import("etiquette_hooks.zig");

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
        std.debug.assert(self.hook_event_name == null or
            self.hook_event_name.?.len <= std.math.maxInt(u32));
        const resolved = kindFromName(self.hook_event_name);
        std.debug.assert(self.hook_event_name != null or resolved == .unknown);
        return resolved;
    }
};

pub fn kindFromName(name: ?[]const u8) EventKind {
    const value = name orelse return .unknown;
    std.debug.assert(value.len <= std.math.maxInt(u32));
    if (std.mem.eql(u8, value, "SessionStart")) return .session_start;
    if (std.mem.eql(u8, value, "UserPromptSubmit")) return .user_prompt_submit;
    if (std.mem.eql(u8, value, "Stop")) return .stop;
    return .unknown;
}

pub const EventParseError = std.mem.Allocator.Error || error{InvalidHookEvent};

pub fn parseEvent(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) EventParseError!std.json.Parsed(Event) {
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    const parsed = std.json.parseFromSlice(Event, allocator, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHookEvent,
    };
    std.debug.assert(parsed.value.hook_event_name == null or
        parsed.value.hook_event_name.?.len <= bytes.len);
    std.debug.assert(parsed.value.session_id == null or parsed.value.session_id.?.len <= bytes.len);
    return parsed;
}

pub fn contextAlloc(allocator: std.mem.Allocator, block: []const u8) ![]u8 {
    std.debug.assert(block.len <= std.math.maxInt(u32));
    const encoded = try contextAllocFor(allocator, "SessionStart", block);
    std.debug.assert(encoded.len >= block.len);
    std.debug.assert(encoded.len > 0);
    return encoded;
}

pub fn handle(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: HandleOptions,
    input: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    std.debug.assert(input.len <= max_event_bytes);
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
        .session_start => try handleSessionStart(
            allocator,
            io,
            environment,
            options,
            parsed.value,
            stdout,
            stderr,
        ),
        .user_prompt_submit => try handleUserPromptSubmit(
            allocator,
            io,
            options,
            parsed.value,
            stdout,
            stderr,
        ),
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
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    const cwd = event.cwd orelse {
        try stderr.writeAll("Codex SessionStart hook: missing cwd.\n");
        return;
    };
    if (cwd.len == 0) {
        try stderr.writeAll("Codex SessionStart hook: cwd is empty.\n");
        return;
    }
    std.debug.assert(cwd.len > 0);

    try startAndEmit(
        allocator,
        io,
        environment,
        options,
        session_id,
        cwd,
        stdout,
        stderr,
    );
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
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    std.debug.assert(cwd.len > 0);
    const interval = options.startup_interval.get() catch |err| interval: {
        try stderr.print("Codex SessionStart hook: cannot read reminder interval: " ++
            "{s}; using {d}.\n", .{
            @errorName(err),
            etiquette.default_reminder_every,
        });
        break :interval etiquette.default_reminder_every;
    };

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "Codex SessionStart hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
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
            try stderr.print(
                "Codex SessionStart hook: cannot record session: {s}\n",
                .{@errorName(err)},
            );
            return;
        },
    } orelse return;
    defer allocator.free(block);
    std.debug.assert(block.len > 0);

    try emitBlock(allocator, block, stdout);
}

fn emitBlock(allocator: std.mem.Allocator, block: []const u8, stdout: *std.Io.Writer) !void {
    std.debug.assert(block.len > 0);
    std.debug.assert(block.len <= std.math.maxInt(u32));
    const encoded = try contextAlloc(allocator, block);
    defer allocator.free(encoded);
    std.debug.assert(encoded.len > block.len);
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
    std.debug.assert(session_id.len > 0);
    std.debug.assert(turn_id.len > 0);
    std.debug.assert(turn_id.len <= etiquette_hooks.max_turn_id_bytes);

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "Codex UserPromptSubmit hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
        return;
    };
    defer store.deinit();

    const result = store.submit(
        etiquette_hooks.harness_codex,
        session_id,
        turn_id,
    ) catch |err| switch (err) {
        error.InvalidTurnId => {
            try stderr.writeAll("Codex UserPromptSubmit hook: turn_id is empty or too long.\n");
            return;
        },
        else => {
            try stderr.print(
                "Codex UserPromptSubmit hook: cannot record submission: {s}\n",
                .{@errorName(err)},
            );
            return;
        },
    };
    if (result != .reminder) return;
    std.debug.assert(etiquette.reminder_sentence.len > 0);

    const encoded = try contextAllocFor(allocator, "UserPromptSubmit", etiquette.reminder_sentence);
    defer allocator.free(encoded);
    std.debug.assert(encoded.len > etiquette.reminder_sentence.len);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}
