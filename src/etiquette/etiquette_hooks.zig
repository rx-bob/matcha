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

pub fn contextAllocFor(allocator: std.mem.Allocator, event_name: []const u8, block: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, HookOutput{
        .hookSpecificOutput = .{
            .hookEventName = event_name,
            .additionalContext = block,
        },
    }, .{});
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

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root_override: ?[]const u8) StateError!StateStore {
        const root = if (root_override) |value|
            try allocator.dupe(u8, value)
        else
            try path.expandHomePath(allocator, "~/.matcha/etiquette");
        return .{ .allocator = allocator, .io = io, .root = root };
    }

    pub fn deinit(self: *StateStore) void {
        self.allocator.free(self.root);
    }

    pub fn hasSession(self: *const StateStore, harness: []const u8, session_id: []const u8) !bool {
        const file_path = try statePathAlloc(self.allocator, self.root, harness, session_id);
        defer self.allocator.free(file_path);
        return self.fileExists(file_path);
    }

    fn fileExists(self: *const StateStore, file_path: []const u8) !bool {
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
        return self.claim(.{
            .harness = harness,
            .session_id = session_id,
            .cwd = cwd,
            .interval = normalizedInterval(interval),
        });
    }

    fn claim(self: *const StateStore, state: SessionState) !bool {
        const file_path = try statePathAlloc(self.allocator, self.root, state.harness, state.session_id);
        defer self.allocator.free(file_path);

        const encoded = try std.json.Stringify.valueAlloc(self.allocator, state, .{});
        defer self.allocator.free(encoded);

        const parent = std.fs.path.dirname(file_path) orelse ".";
        try std.Io.Dir.cwd().createDirPath(self.io, parent);

        const file = std.Io.Dir.cwd().createFile(self.io, file_path, .{ .exclusive = true }) catch |err| switch (err) {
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
        if (!validSessionId(previous_id) or !validSessionId(session_id)) return .none;
        if (std.mem.eql(u8, previous_id, session_id)) return .none;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const target_path = try statePathAlloc(a, self.root, harness, session_id);
        if (try self.fileExists(target_path)) return .already_present;

        const previous_path = try statePathAlloc(a, self.root, harness, previous_id);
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

        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, previous_path, a, .limited(16 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .none,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(SessionState, a, bytes, .{ .allocate = .alloc_always }) catch {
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

        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, file_path, a, .limited(16 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(SessionState, a, bytes, .{ .allocate = .alloc_always }) catch {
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
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const file_path = try statePathAlloc(a, self.root, harness, session_id);
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, file_path, a, .limited(16 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(SessionState, a, bytes, .{ .allocate = .alloc_always }) catch {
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

        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, file_path, a, .limited(16 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .neutral,
            else => return err,
        };
        var parsed = std.json.parseFromSlice(SessionState, a, bytes, .{ .allocate = .alloc_always }) catch {
            return error.InvalidSessionState;
        };
        defer parsed.deinit();

        if (!parsed.value.active) return .neutral;

        var next = parsed.value;
        var changed = false;
        var result: SubmitResult = .neutral;

        if (observation.turn_id) |turn_id| {
            if (validTurnId(turn_id)) {
                const replayed = if (next.last_turn_id) |previous|
                    std.mem.eql(u8, previous, turn_id)
                else
                    false;
                if (!replayed) {
                    result = switch (etiquette.deliveryFor(next.submissions, next.interval)) {
                        .reminder => .reminder,
                        .startup, .none => .none,
                    };
                    next.submissions +|= 1;
                    next.last_turn_id = turn_id;
                    changed = true;
                }
            }
        }

        const stored: CursorSnapshot = .{
            .offset = next.transcript_offset,
            .records = next.transcript_records,
            .user_inputs = next.transcript_user_inputs,
            .discarding_long_line = next.transcript_discarding_long_line,
        };
        if (observation.truncated or observation.cursor.offset >= stored.offset) {
            if (!cursorSnapshotEqual(stored, observation.cursor)) {
                next.transcript_offset = observation.cursor.offset;
                next.transcript_records = observation.cursor.records;
                next.transcript_user_inputs = observation.cursor.user_inputs;
                next.transcript_discarding_long_line = observation.cursor.discarding_long_line;
                changed = true;
            }
        }

        if (!changed) return result;
        try replaceStateAtomically(a, self.io, file_path, next);
        return result;
    }
};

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
    const encoded = try std.json.Stringify.valueAlloc(allocator, state, .{});
    const temporary_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{file_path});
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
    return if (interval == 0) etiquette.default_reminder_every else interval;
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
    if (isManagedChild(environment)) return null;
    if (try store.hasSession(harness, session_id)) return null;

    const block = try etiquette.loadBlock(allocator, io, cwd, diagnostics) orelse return null;
    errdefer allocator.free(block);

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
    return session_id.len > 0 and session_id.len <= max_session_id_bytes;
}

pub fn validTurnId(turn_id: []const u8) bool {
    return turn_id.len > 0 and turn_id.len <= max_turn_id_bytes;
}

pub fn statePathAlloc(
    allocator: std.mem.Allocator,
    root: []const u8,
    harness: []const u8,
    session_id: []const u8,
) ![]u8 {
    if (!validSessionId(session_id)) return error.InvalidSessionId;
    const encoded_id = try hexAlloc(allocator, session_id);
    defer allocator.free(encoded_id);
    return std.fs.path.join(allocator, &.{ root, "sessions", harness, encoded_id });
}

fn hexAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const output = try allocator.alloc(u8, input.len * 2);
    for (input, 0..) |byte, index| {
        output[index * 2] = digits[byte >> 4];
        output[index * 2 + 1] = digits[byte & 0x0f];
    }
    return output;
}

pub fn testStateStore(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, io: std.Io, name: []const u8) !StateStore {
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
    defer allocator.free(root);
    return StateStore.init(allocator, io, root);
}

pub fn readTestState(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    harness: []const u8,
    session_id: []const u8,
) !std.json.Parsed(SessionState) {
    const file_path = try statePathAlloc(allocator, root, harness, session_id);
    defer allocator.free(file_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024));
    defer allocator.free(bytes);
    return std.json.parseFromSlice(SessionState, allocator, bytes, .{ .allocate = .alloc_always });
}
