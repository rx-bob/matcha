const std = @import("std");

pub const etiquette = @import("etiquette.zig");
pub const etiquette_hooks = @import("etiquette_hooks.zig");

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
            if (present_after) return;
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
        .resumed => {
            if (present_before or inherited or present_after) return;
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
        .compact => {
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
