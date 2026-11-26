const std = @import("std");

pub const etiquette = @import("etiquette.zig");
pub const path = @import("../path.zig");

pub const max_event_bytes: usize = 1024 * 1024;

pub const max_session_id_bytes: usize = 96;
pub const max_turn_id_bytes: usize = 96;

pub const harness_codex = "codex";
pub const harness_droid = "droid";
pub const harness_agy = "agy";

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

const HookSpecificOutput = struct {
    hookEventName: []const u8,
    additionalContext: []const u8,
};

const HookOutput = struct {
    hookSpecificOutput: HookSpecificOutput,
};

pub fn contextAllocFor(
    allocator: std.mem.Allocator,
    event_name: []const u8,
    block: []const u8,
) ![]u8 {
    std.debug.assert(event_name.len > 0);
    std.debug.assert(block.len <= std.math.maxInt(u32));
    const encoded = try std.json.Stringify.valueAlloc(allocator, HookOutput{
        .hookSpecificOutput = .{
            .hookEventName = event_name,
            .additionalContext = block,
        },
    }, .{});
    std.debug.assert(encoded.len > block.len);
    return encoded;
}

pub const StateError = std.mem.Allocator.Error || error{
    InvalidSessionId,
    MissingHome,
};

pub const SessionState = struct {
    schema_version: u32 = 1,
    harness: []const u8,
    session_id: []const u8,
    cwd: []const u8,
    active: bool = true,
    interval: u32 = etiquette.default_reminder_every,
    submissions: u32 = 0,
    last_turn_id: ?[]const u8 = null,
    transcript_offset: u64 = 0,
    transcript_records: u64 = 0,
    transcript_user_inputs: u64 = 0,
    transcript_discarding_long_line: bool = false,
};

pub const CursorSnapshot = struct {
    offset: u64 = 0,
    records: u64 = 0,
    user_inputs: u64 = 0,
    discarding_long_line: bool = false,
};

pub const SessionSnapshot = struct {
    active: bool,
    cursor: CursorSnapshot,
};

pub const AgyObservation = struct {
    cursor: CursorSnapshot,
    truncated: bool = false,
    turn_id: ?[]const u8 = null,
};

pub const StateStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        root_override: ?[]const u8,
    ) StateError!StateStore {
        std.debug.assert(root_override == null or root_override.?.len > 0);
        const root = if (root_override) |value| blk: {
            std.debug.assert(value.len > 0);
            break :blk try allocator.dupe(u8, value);
        } else try path.expandHomePath(allocator, "~/.matcha/etiquette");
        std.debug.assert(root.len > 0);
        std.debug.assert(root.len <= std.math.maxInt(u32));
        return .{ .allocator = allocator, .io = io, .root = root };
    }

    pub fn deinit(self: *StateStore) void {
        std.debug.assert(self.root.len > 0);
        self.allocator.free(self.root);
    }

    pub fn hasSession(self: *const StateStore, harness: []const u8, session_id: []const u8) !bool {
        std.debug.assert(harness.len > 0);
        std.debug.assert(session_id.len > 0);
        std.debug.assert(harness.len <= std.math.maxInt(u32));
        std.debug.assert(session_id.len <= std.math.maxInt(u32));
        const file_path = try statePathAlloc(self.allocator, self.root, harness, session_id);
        defer self.allocator.free(file_path);
        return self.fileExists(file_path);
    }

    fn fileExists(self: *const StateStore, file_path: []const u8) !bool {
        std.debug.assert(file_path.len > 0);
        std.debug.assert(file_path.len <= std.math.maxInt(u32));
        _ = std.Io.Dir.cwd().statFile(self.io, file_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    pub fn activate(
        self: *const StateStore,
        harness: []const u8,
        session_id: []const u8,
        cwd: []const u8,
        interval: u32,
    ) !bool {
        std.debug.assert(harness.len > 0);
        std.debug.assert(session_id.len > 0);
        std.debug.assert(cwd.len > 0);
        std.debug.assert(harness.len <= std.math.maxInt(u32));
        const activated = try self.claim(.{
            .harness = harness,
            .session_id = session_id,
            .cwd = cwd,
            .interval = normalizedInterval(interval),
        });
        return activated;
    }

    fn claim(self: *const StateStore, state: SessionState) !bool {
        std.debug.assert(state.harness.len > 0);
        std.debug.assert(state.session_id.len > 0);
        std.debug.assert(state.cwd.len > 0);
        std.debug.assert(state.harness.len <= std.math.maxInt(u32));
        const file_path = try statePathAlloc(
            self.allocator,
            self.root,
            state.harness,
            state.session_id,
        );
        defer self.allocator.free(file_path);
        std.debug.assert(file_path.len > 0);

        const encoded = try std.json.Stringify.valueAlloc(self.allocator, state, .{});
        defer self.allocator.free(encoded);
        std.debug.assert(encoded.len > 0);

        const parent = std.fs.path.dirname(file_path) orelse ".";
        try std.Io.Dir.cwd().createDirPath(self.io, parent);

        const file = std.Io.Dir.cwd().createFile(
            self.io,
            file_path,
            .{ .exclusive = true },
        ) catch |err| switch (err) {
            error.PathAlreadyExists => return false,
            else => return err,
        };
        var open = true;
        defer if (open) file.close(self.io);
        errdefer std.Io.Dir.cwd().deleteFile(self.io, file_path) catch {};
        try file.writeStreamingAll(self.io, encoded);
        try file.sync(self.io);
        file.close(self.io);
        open = false;
        return true;
    }

    pub fn carryOver(
        self: *const StateStore,
        harness: []const u8,
        previous_id: []const u8,
        session_id: []const u8,
        cwd: []const u8,
    ) !CarryResult {
        std.debug.assert(harness.len > 0);
        std.debug.assert(cwd.len > 0);
        if (!validSessionId(previous_id) or !validSessionId(session_id)) return .none;
        if (std.mem.eql(u8, previous_id, session_id)) return .none;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const target_path = try statePathAlloc(a, self.root, harness, session_id);
        std.debug.assert(target_path.len > 0);
        if (try self.fileExists(target_path)) return .already_present;

        const previous_path = try statePathAlloc(a, self.root, harness, previous_id);
        std.debug.assert(previous_path.len > 0);
        if (!try self.fileExists(previous_path)) return .none;

        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{previous_path});
        const lock = std.Io.Dir.cwd().createFile(self.io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
        }) catch |err| switch (err) {
            error.FileNotFound => return .none,
            else => return err,
        };
        defer lock.close(self.io);

        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            previous_path,
            a,
            .limited(16 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return .none,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(
            SessionState,
            a,
            bytes,
            .{ .allocate = .alloc_always },
        ) catch {
            return error.InvalidSessionState;
        };
        defer parsed.deinit();

        const previous = parsed.value;
        const carried = try self.claim(.{
            .schema_version = previous.schema_version,
            .harness = harness,
            .session_id = session_id,
            .cwd = cwd,
            .active = previous.active,
            .interval = previous.interval,
            .submissions = previous.submissions,
            .last_turn_id = previous.last_turn_id,
            .transcript_offset = previous.transcript_offset,
            .transcript_records = previous.transcript_records,
            .transcript_user_inputs = previous.transcript_user_inputs,
            .transcript_discarding_long_line = previous.transcript_discarding_long_line,
        });
        return if (carried) .carried else .already_present;
    }

    pub fn submit(
        self: *const StateStore,
        harness: []const u8,
        session_id: []const u8,
        turn_id: []const u8,
    ) !SubmitResult {
        if (!validTurnId(turn_id)) return error.InvalidTurnId;
        std.debug.assert(harness.len > 0);
        std.debug.assert(session_id.len > 0);
        std.debug.assert(turn_id.len > 0);
        std.debug.assert(turn_id.len <= max_turn_id_bytes);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const file_path = try statePathAlloc(a, self.root, harness, session_id);
        _ = std.Io.Dir.cwd().statFile(self.io, file_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };

        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{file_path});
        const file = std.Io.Dir.cwd().createFile(self.io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
        }) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };
        defer file.close(self.io);

        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            file_path,
            a,
            .limited(16 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(
            SessionState,
            a,
            bytes,
            .{ .allocate = .alloc_always },
        ) catch {
            return error.InvalidSessionState;
        };
        defer parsed.deinit();

        if (!parsed.value.active) return .neutral;
        if (parsed.value.last_turn_id) |previous| {
            if (std.mem.eql(u8, previous, turn_id)) return .neutral;
        }

        const delivery = etiquette.deliveryFor(parsed.value.submissions, parsed.value.interval);
        var next = parsed.value;
        next.submissions +|= 1;
        next.last_turn_id = turn_id;
        std.debug.assert(next.submissions >= parsed.value.submissions);
        std.debug.assert(next.submissions > 0);

        try replaceStateAtomically(a, self.io, file_path, next);

        return switch (delivery) {
            .reminder => .reminder,
            .startup, .none => .none,
        };
    }

    pub fn cursorSnapshot(
        self: *const StateStore,
        harness: []const u8,
        session_id: []const u8,
    ) !?SessionSnapshot {
        std.debug.assert(harness.len > 0);
        std.debug.assert(session_id.len > 0);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const file_path = try statePathAlloc(a, self.root, harness, session_id);
        std.debug.assert(file_path.len > 0);
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            file_path,
            a,
            .limited(16 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(
            SessionState,
            a,
            bytes,
            .{ .allocate = .alloc_always },
        ) catch {
            return error.InvalidSessionState;
        };
        defer parsed.deinit();
        return .{
            .active = parsed.value.active,
            .cursor = .{
                .offset = parsed.value.transcript_offset,
                .records = parsed.value.transcript_records,
                .user_inputs = parsed.value.transcript_user_inputs,
                .discarding_long_line = parsed.value.transcript_discarding_long_line,
            },
        };
    }

    pub fn recordAgyObservation(
        self: *const StateStore,
        harness: []const u8,
        session_id: []const u8,
        observation: AgyObservation,
    ) !SubmitResult {
        if (!validSessionId(session_id)) return error.InvalidSessionId;
        std.debug.assert(harness.len > 0);
        std.debug.assert(session_id.len > 0);
        std.debug.assert(session_id.len <= max_session_id_bytes);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const file_path = try statePathAlloc(a, self.root, harness, session_id);
        std.debug.assert(file_path.len > 0);
        _ = std.Io.Dir.cwd().statFile(self.io, file_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };

        const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{file_path});
        const file = std.Io.Dir.cwd().createFile(self.io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
        }) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };
        defer file.close(self.io);

        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            file_path,
            a,
            .limited(16 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(
            SessionState,
            a,
            bytes,
            .{ .allocate = .alloc_always },
        ) catch {
            return error.InvalidSessionState;
        };
        defer parsed.deinit();

        if (!parsed.value.active) return .neutral;

        var next = parsed.value;
        const turn = advanceTurn(&next, observation.turn_id);
        const changed = applyCursor(&next, observation.truncated, observation.cursor);
        std.debug.assert(!changed or observation.truncated or
            next.transcript_offset >= parsed.value.transcript_offset);

        if (!turn.changed and !changed) return turn.result;
        try replaceStateAtomically(a, self.io, file_path, next);
        return turn.result;
    }
};

const TurnAdvance = struct {
    result: SubmitResult = .neutral,
    changed: bool = false,
};

fn advanceTurn(state: *SessionState, turn_id: ?[]const u8) TurnAdvance {
    std.debug.assert(state.harness.len > 0);
    std.debug.assert(validSessionId(state.session_id));
    const turn = turn_id orelse return .{};
    if (!validTurnId(turn)) return .{};
    std.debug.assert(turn.len <= max_turn_id_bytes);
    const replayed = if (state.last_turn_id) |previous|
        std.mem.eql(u8, previous, turn)
    else
        false;
    if (replayed) return .{};

    const result: SubmitResult = switch (etiquette.deliveryFor(state.submissions, state.interval)) {
        .reminder => .reminder,
        .startup, .none => .none,
    };
    const previous_submissions = state.submissions;
    state.submissions +|= 1;
    state.last_turn_id = turn;
    std.debug.assert(state.submissions >= previous_submissions);
    return .{ .result = result, .changed = true };
}

fn applyCursor(state: *SessionState, truncated: bool, cursor: CursorSnapshot) bool {
    std.debug.assert(state.harness.len > 0);
    std.debug.assert(validSessionId(state.session_id));
    const stored: CursorSnapshot = .{
        .offset = state.transcript_offset,
        .records = state.transcript_records,
        .user_inputs = state.transcript_user_inputs,
        .discarding_long_line = state.transcript_discarding_long_line,
    };
    if (!(truncated or cursor.offset >= stored.offset)) return false;
    if (cursorSnapshotEqual(stored, cursor)) return false;

    state.transcript_offset = cursor.offset;
    state.transcript_records = cursor.records;
    state.transcript_user_inputs = cursor.user_inputs;
    state.transcript_discarding_long_line = cursor.discarding_long_line;
    std.debug.assert(cursorSnapshotEqual(.{
        .offset = state.transcript_offset,
        .records = state.transcript_records,
        .user_inputs = state.transcript_user_inputs,
        .discarding_long_line = state.transcript_discarding_long_line,
    }, cursor));
    return true;
}

fn cursorSnapshotEqual(left: CursorSnapshot, right: CursorSnapshot) bool {
    return left.offset == right.offset and
        left.records == right.records and
        left.user_inputs == right.user_inputs and
        left.discarding_long_line == right.discarding_long_line;
}

fn replaceStateAtomically(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    state: SessionState,
) !void {
    std.debug.assert(file_path.len > 0);
    std.debug.assert(state.harness.len > 0);
    std.debug.assert(state.session_id.len > 0);
    const encoded = try std.json.Stringify.valueAlloc(allocator, state, .{});
    const temporary_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{file_path});
    std.debug.assert(temporary_path.len > file_path.len);
    errdefer std.Io.Dir.cwd().deleteFile(io, temporary_path) catch {};
    const output = try std.Io.Dir.cwd().createFile(io, temporary_path, .{ .truncate = true });
    var output_open = true;
    defer if (output_open) output.close(io);
    try output.writeStreamingAll(io, encoded);
    try output.sync(io);
    output.close(io);
    output_open = false;
    try std.Io.Dir.rename(std.Io.Dir.cwd(), temporary_path, std.Io.Dir.cwd(), file_path, io);
}

pub const SubmitResult = enum {
    neutral,
    none,
    reminder,
};

pub const CarryResult = enum {
    none,
    carried,
    already_present,
};

fn normalizedInterval(interval: u32) u32 {
    const normalized = if (interval == 0) etiquette.default_reminder_every else interval;
    std.debug.assert(normalized > 0);
    return normalized;
}

pub fn startSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *const StateStore,
    harness: []const u8,
    session_id: []const u8,
    cwd: []const u8,
    interval: u32,
    environment: *const std.process.Environ.Map,
    diagnostics: ?*std.Io.Writer,
) !?[]u8 {
    std.debug.assert(harness.len > 0);
    std.debug.assert(session_id.len > 0);
    std.debug.assert(cwd.len > 0);
    if (isManagedChild(environment)) return null;
    if (try store.hasSession(harness, session_id)) return null;

    const block = try etiquette.loadBlock(allocator, io, cwd, diagnostics) orelse return null;
    errdefer allocator.free(block);
    std.debug.assert(block.len > 0);

    if (!try store.activate(harness, session_id, cwd, interval)) {
        allocator.free(block);
        return null;
    }
    return block;
}

pub fn isManagedChild(environment: *const std.process.Environ.Map) bool {
    return environment.get("MATCHA_LOOP_ID") != null;
}

pub fn validSessionId(session_id: []const u8) bool {
    std.debug.assert(max_session_id_bytes < std.math.maxInt(u32));
    return session_id.len > 0 and session_id.len <= max_session_id_bytes;
}

pub fn validTurnId(turn_id: []const u8) bool {
    std.debug.assert(max_turn_id_bytes < std.math.maxInt(u32));
    return turn_id.len > 0 and turn_id.len <= max_turn_id_bytes;
}

pub fn statePathAlloc(
    allocator: std.mem.Allocator,
    root: []const u8,
    harness: []const u8,
    session_id: []const u8,
) ![]u8 {
    std.debug.assert(root.len > 0);
    std.debug.assert(harness.len > 0);
    if (!validSessionId(session_id)) return error.InvalidSessionId;
    const encoded_id = try hexAlloc(allocator, session_id);
    defer allocator.free(encoded_id);
    const result = try std.fs.path.join(allocator, &.{ root, "sessions", harness, encoded_id });
    std.debug.assert(result.len > root.len);
    return result;
}

fn hexAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    std.debug.assert(input.len <= std.math.maxInt(usize) / 2);
    const digits = "0123456789abcdef";
    const output = try allocator.alloc(u8, input.len * 2);
    std.debug.assert(output.len == input.len * 2);
    for (input, 0..) |byte, index| {
        output[index * 2] = digits[byte >> 4];
        output[index * 2 + 1] = digits[byte & 0x0f];
    }
    return output;
}

pub fn testStateStore(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    io: std.Io,
    name: []const u8,
) !StateStore {
    std.debug.assert(name.len > 0);
    const root = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/{s}",
        .{ tmp.sub_path, name },
    );
    defer allocator.free(root);
    std.debug.assert(root.len > name.len);
    return StateStore.init(allocator, io, root);
}

pub fn readTestState(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    harness: []const u8,
    session_id: []const u8,
) !std.json.Parsed(SessionState) {
    std.debug.assert(root.len > 0);
    std.debug.assert(harness.len > 0);
    std.debug.assert(session_id.len > 0);
    const file_path = try statePathAlloc(allocator, root, harness, session_id);
    defer allocator.free(file_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024));
    defer allocator.free(bytes);
    std.debug.assert(bytes.len <= 16 * 1024);
    return std.json.parseFromSlice(SessionState, allocator, bytes, .{ .allocate = .alloc_always });
}
