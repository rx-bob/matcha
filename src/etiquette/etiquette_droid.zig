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

const Source = enum { startup, resumed, clear, compact };

fn sourceFromName(name: []const u8) ?Source {
    std.debug.assert(name.len <= std.math.maxInt(u32));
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
    std.debug.assert(input.len <= std.math.maxInt(u32));
    std.debug.assert(input.len <= max_event_bytes);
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
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);

    const turn_id = (try turnIdAlloc(allocator, io, event, stderr)) orelse return;
    defer allocator.free(turn_id);
    std.debug.assert(turn_id.len > 0);

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "Droid UserPromptSubmit hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
        return;
    };
    defer store.deinit();

    const result = store.submit(
        etiquette_hooks.harness_droid,
        session_id,
        turn_id,
    ) catch |err| switch (err) {
        error.InvalidTurnId => {
            try stderr.writeAll("Droid UserPromptSubmit hook: message_id is empty or too long.\n");
            return;
        },
        else => {
            try stderr.print(
                "Droid UserPromptSubmit hook: cannot record submission: {s}\n",
                .{@errorName(err)},
            );
            return;
        },
    };
    if (result != .reminder) return;
    std.debug.assert(etiquette.reminder_sentence.len > 0);

    const encoded = try etiquette_hooks.contextAllocFor(
        allocator,
        "UserPromptSubmit",
        etiquette.reminder_sentence,
    );
    defer allocator.free(encoded);
    std.debug.assert(encoded.len > etiquette.reminder_sentence.len);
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
        std.debug.assert(message_id.len > 0);
        std.debug.assert(message_id.len <= etiquette_hooks.max_turn_id_bytes);
        return try allocator.dupe(u8, message_id);
    }

    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const random_value = std.mem.readInt(u64, &random_bytes, .big);
    const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
    const turn_id = try std.fmt.allocPrint(allocator, "noid-{x}-{x:0>16}", .{
        @as(u64, @intCast(@max(0, timestamp))),
        random_value,
    });
    std.debug.assert(turn_id.len > "noid-".len + 16);
    return turn_id;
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
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    std.debug.assert(cwd.len > 0);
    const source = sourceFromName(event.source orelse {
        try stderr.writeAll("Droid SessionStart hook: missing source.\n");
        return;
    }) orelse {
        try stderr.print("Droid SessionStart hook: unsupported source: {s}\n", .{event.source.?});
        return;
    };

    const previous_id = try previousSessionId(event, stderr);

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "Droid SessionStart hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
        return;
    };
    defer store.deinit();

    const presence = resolvePresence(&store, previous_id, session_id, cwd, stderr) catch return;
    try dispatchSource(
        allocator,
        io,
        environment,
        options,
        source,
        session_id,
        cwd,
        presence,
        stdout,
        stderr,
    );
}

fn previousSessionId(event: Event, stderr: *std.Io.Writer) !?[]const u8 {
    var previous_id = event.previous_session_id;
    if (previous_id) |value| {
        if (!etiquette_hooks.validSessionId(value)) {
            try stderr.writeAll("Droid SessionStart hook: ignoring invalid previous_session_id.\n");
            previous_id = null;
        }
    }
    std.debug.assert(previous_id == null or
        etiquette_hooks.validSessionId(previous_id.?));
    return previous_id;
}

const SessionPresence = struct {
    before: bool = false,
    inherited: bool = false,
    after: bool = false,
};

fn resolvePresence(
    store: *const etiquette_hooks.StateStore,
    previous_id: ?[]const u8,
    session_id: []const u8,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) !SessionPresence {
    std.debug.assert(session_id.len > 0);
    std.debug.assert(cwd.len > 0);
    std.debug.assert(previous_id == null or etiquette_hooks.validSessionId(previous_id.?));

    const before = try sessionPresent(store, session_id, stderr);
    var inherited = false;
    if (!before) {
        if (previous_id) |value| {
            if (!std.mem.eql(u8, value, session_id)) {
                inherited = try carryOverSession(store, value, session_id, cwd, stderr) == .carried;
            }
        }
    }
    std.debug.assert(!inherited or !before);

    const after = if (inherited) true else try sessionPresent(store, session_id, stderr);
    std.debug.assert(previous_id == null or previous_id.?.len > 0);
    return .{ .before = before, .inherited = inherited, .after = after };
}

fn sessionPresent(
    store: *const etiquette_hooks.StateStore,
    session_id: []const u8,
    stderr: *std.Io.Writer,
) !bool {
    std.debug.assert(session_id.len > 0);
    std.debug.assert(session_id.len <= etiquette_hooks.max_session_id_bytes);
    return store.hasSession(etiquette_hooks.harness_droid, session_id) catch |err| {
        try stderr.print(
            "Droid SessionStart hook: cannot inspect session: {s}\n",
            .{@errorName(err)},
        );
        return err;
    };
}

fn carryOverSession(
    store: *const etiquette_hooks.StateStore,
    previous_id: []const u8,
    session_id: []const u8,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) !etiquette_hooks.CarryResult {
    std.debug.assert(previous_id.len > 0);
    std.debug.assert(session_id.len > 0);
    std.debug.assert(cwd.len > 0);
    return store.carryOver(
        etiquette_hooks.harness_droid,
        previous_id,
        session_id,
        cwd,
    ) catch |err| {
        try stderr.print(
            "Droid SessionStart hook: cannot carry session state: {s}\n",
            .{@errorName(err)},
        );
        return err;
    };
}

fn dispatchSource(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    options: HandleOptions,
    source: Source,
    session_id: []const u8,
    cwd: []const u8,
    presence: SessionPresence,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(session_id.len > 0);
    std.debug.assert(cwd.len > 0);
    switch (source) {
        .startup, .clear => {
            if (presence.before) return;
            if (presence.inherited) {
                try emitExistingBlock(allocator, io, cwd, stdout, stderr);
                return;
            }
            if (presence.after) return;
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
        .resumed => {
            if (presence.before or presence.inherited or presence.after) return;
            try startAndEmit(allocator, io, environment, options, session_id, cwd, stdout, stderr);
        },
        .compact => {
            if (presence.after) {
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
    std.debug.assert(session_id.len > 0);
    std.debug.assert(cwd.len > 0);
    const interval = options.startup_interval.get() catch |err| interval: {
        try stderr.print("Droid SessionStart hook: cannot read reminder interval: " ++
            "{s}; using {d}.\n", .{
            @errorName(err),
            etiquette.default_reminder_every,
        });
        break :interval etiquette.default_reminder_every;
    };

    var store = etiquette_hooks.StateStore.init(allocator, io, options.state_root) catch |err| {
        try stderr.print(
            "Droid SessionStart hook: cannot resolve state directory: {s}\n",
            .{@errorName(err)},
        );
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
            try stderr.print(
                "Droid SessionStart hook: cannot record session: {s}\n",
                .{@errorName(err)},
            );
            return;
        },
    } orelse return;
    defer allocator.free(block);
    std.debug.assert(block.len > 0);
    try emitBlock(allocator, block, stdout);
}

fn emitExistingBlock(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(cwd.len > 0);
    const block = etiquette.loadBlock(allocator, io, cwd, stderr) catch |err| {
        try stderr.print(
            "Droid SessionStart hook: cannot load etiquette: {s}\n",
            .{@errorName(err)},
        );
        return;
    } orelse return;
    defer allocator.free(block);
    std.debug.assert(block.len > 0);
    try emitBlock(allocator, block, stdout);
}

fn emitBlock(allocator: std.mem.Allocator, block: []const u8, stdout: *std.Io.Writer) !void {
    std.debug.assert(block.len > 0);
    const encoded = try etiquette_hooks.contextAllocFor(allocator, "SessionStart", block);
    defer allocator.free(encoded);
    std.debug.assert(encoded.len > block.len);
    try stdout.writeAll(encoded);
    try stdout.writeByte('\n');
}
