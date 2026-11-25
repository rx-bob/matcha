const std = @import("std");

const etiquette = @import("etiquette.zig");
const path = @import("path.zig");

/// Maximum hook event bytes read from stdin.
pub const max_event_bytes: usize = 1024 * 1024;

/// Maximum opaque session identifier bytes accepted before encoding.
pub const max_session_id_bytes: usize = 96;
/// Maximum opaque host event identity bytes accepted for deduplication.
pub const max_turn_id_bytes: usize = 96;

pub const harness_codex = "codex";
pub const harness_droid = "droid";
pub const harness_agy = "agy";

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

/// Shared per-session activation record for native hook adapters.
///
/// Only activation and the worker submission count live here. Raw prompts,
/// rule text and transcripts never enter this file.
pub const SessionState = struct {
    schema_version: u32 = 1,
    harness: []const u8,
    session_id: []const u8,
    cwd: []const u8,
    active: bool = true,
    /// Pinned from the global user setting when this session activates.
    interval: u32 = etiquette.default_reminder_every,
    submissions: u32 = 0,
    /// Stable host event identity used to deduplicate repeated hook calls.
    last_turn_id: ?[]const u8 = null,
    /// Transcript cursor for hosts that expose user turns through a JSONL
    /// transcript. Only positions are stored; transcript content never enters
    /// this record. The defaults keep pre-agy records readable.
    transcript_offset: u64 = 0,
    transcript_records: u64 = 0,
    transcript_user_inputs: u64 = 0,
    transcript_discarding_long_line: bool = false,
};

/// Position-only view of the agy transcript cursor.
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

/// One observation of a host transcript, reported by the adapter.
pub const AgyObservation = struct {
    cursor: CursorSnapshot,
    /// The scan reset its cursor because the transcript rotated or truncated.
    truncated: bool = false,
    /// Identity of the single user submission seen in this scan. Null when the
    /// scan observed no new boundary or the host exposes no boundary at all.
    turn_id: ?[]const u8 = null,
};

/// Stores one small activation record per harness and opaque session ID.
/// The default root is outside any project at `~/.matcha/etiquette`.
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

    /// Check for an existing activation without reading rules or creating state.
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

    /// Claim the first activation for a session.
    ///
    /// The exclusive create is the idempotence boundary: a repeated startup or
    /// resume sees the existing record and returns false without rewriting it.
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

    /// Carry an existing conversation into a replacement session identifier.
    ///
    /// The previous record is read under its submission lock. The replacement
    /// is claimed exclusively and keeps the pinned interval, submission count
    /// and replay identity. The previous record is never rewritten.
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

    /// Record one distinct host submission and report whether a reminder is
    /// due. The lock covers the read, decision and atomic replacement so
    /// overlapping hook processes cannot lose or duplicate a count.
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

    /// Read the activation record and its transcript cursor without locking.
    /// Records are replaced atomically, so a reader sees a complete record.
    /// Returns null when the session never activated.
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

    /// Commit one transcript scan and, when it revealed a new user submission,
    /// advance the shared reminder schedule. The cursor and the submission are
    /// written under one lock and one atomic replacement.
    ///
    /// A repeated submission identity is neutral and does not advance the
    /// count. A cursor that moved backwards without a truncation signal is
    /// treated as stale and is not written. Returns `.neutral` when no session
    /// record exists, the session is inactive, or nothing was recorded.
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
    /// No activation record, inactive session, or a replay of the same turn.
    neutral,
    /// The turn was recorded but no reminder is due.
    none,
    /// The turn was recorded and the caller should emit one reminder.
    reminder,
};

pub const CarryResult = enum {
    /// No usable previous record, or the identifiers were the same.
    none,
    /// The replacement record was created with the previous counters.
    carried,
    /// The replacement record already existed and was left untouched.
    already_present,
};

fn normalizedInterval(interval: u32) u32 {
    return if (interval == 0) etiquette.default_reminder_every else interval;
}

/// Load the ordered startup block and claim a session exactly once.
///
/// Returns null for a managed Matcha child, an absent or empty rule set, or an
/// already claimed session. The caller owns a returned block.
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

/// Matcha-managed loop children carry this marker and must never touch native
/// adapter state or receive a second copy of the rules.
pub fn isManagedChild(environment: *const std.process.Environ.Map) bool {
    return environment.get("MATCHA_LOOP_ID") != null;
}

pub fn validSessionId(session_id: []const u8) bool {
    return session_id.len > 0 and session_id.len <= max_session_id_bytes;
}

pub fn validTurnId(turn_id: []const u8) bool {
    return turn_id.len > 0 and turn_id.len <= max_turn_id_bytes;
}

/// Build the filesystem-safe record path without creating anything.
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

test "state path includes harness and stays filesystem safe" {
    const a = std.testing.allocator;
    const path_value = try statePathAlloc(a, "/state", harness_codex, "id/with spaces");
    defer a.free(path_value);
    try std.testing.expectEqualStrings("/state/sessions/codex/69642f7769746820737061636573", path_value);
    try std.testing.expectError(error.InvalidSessionId, statePathAlloc(a, "/state", harness_codex, ""));
}

test "activation is idempotent and keeps the first record" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/state", .{tmp.sub_path});
    defer a.free(root);

    var store = try StateStore.init(a, io, root);
    defer store.deinit();
    try std.testing.expect(!try store.hasSession(harness_codex, "session-one"));
    try std.testing.expect(try store.activate(harness_codex, "session-one", "/project one", 5));
    try std.testing.expect(try store.hasSession(harness_codex, "session-one"));
    try std.testing.expect(!try store.activate(harness_codex, "session-one", "/project two", 2));

    const file_path = try statePathAlloc(a, root, harness_codex, "session-one");
    defer a.free(file_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(16 * 1024));
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(SessionState, a, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("/project one", parsed.value.cwd);
    try std.testing.expectEqual(@as(u32, 5), parsed.value.interval);
    try std.testing.expectEqual(@as(u32, 0), parsed.value.submissions);
}

test "carry over preserves counters and leaves the previous record untouched" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();
    try std.testing.expect(try store.activate(harness_droid, "previous", "/project one", 2));
    try std.testing.expectEqual(SubmitResult.none, try store.submit(harness_droid, "previous", "turn-1"));
    try std.testing.expectEqual(SubmitResult.none, try store.submit(harness_droid, "previous", "turn-2"));
    try std.testing.expectEqual(SubmitResult.reminder, try store.submit(harness_droid, "previous", "turn-3"));

    const previous_path = try statePathAlloc(a, store.root, harness_droid, "previous");
    defer a.free(previous_path);
    const previous_before = try std.Io.Dir.cwd().readFileAlloc(io, previous_path, a, .limited(16 * 1024));
    defer a.free(previous_before);

    try std.testing.expectEqual(CarryResult.carried, try store.carryOver(harness_droid, "previous", "replacement", "/project two"));
    try std.testing.expectEqual(CarryResult.already_present, try store.carryOver(harness_droid, "previous", "replacement", "/project three"));

    var state = try readTestState(a, io, store.root, harness_droid, "replacement");
    defer state.deinit();
    try std.testing.expectEqualStrings("replacement", state.value.session_id);
    try std.testing.expectEqualStrings("/project two", state.value.cwd);
    try std.testing.expectEqual(@as(u32, 2), state.value.interval);
    try std.testing.expectEqual(@as(u32, 3), state.value.submissions);
    try std.testing.expectEqualStrings("turn-3", state.value.last_turn_id.?);

    const previous_after = try std.Io.Dir.cwd().readFileAlloc(io, previous_path, a, .limited(16 * 1024));
    defer a.free(previous_after);
    try std.testing.expectEqualStrings(previous_before, previous_after);
}

test "carry over without a previous record creates nothing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();

    try std.testing.expectEqual(CarryResult.none, try store.carryOver(harness_droid, "missing", "replacement", "/project"));
    try std.testing.expectEqual(CarryResult.none, try store.carryOver(harness_droid, "same", "same", "/project"));
    try std.testing.expectEqual(CarryResult.none, try store.carryOver(harness_droid, "", "replacement", "/project"));
    const replacement_path = try statePathAlloc(a, store.root, harness_droid, "replacement");
    defer a.free(replacement_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, replacement_path, .{}));
}

test "managed child and absent rules leave no state" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const state_root = try std.fmt.allocPrint(a, "{s}/state", .{root});
    defer a.free(state_root);
    const empty_cwd = try std.fmt.allocPrint(a, "{s}/empty", .{root});
    defer a.free(empty_cwd);
    try tmp.dir.createDirPath(io, "empty");

    var store = try StateStore.init(a, io, state_root);
    defer store.deinit();

    var managed = std.process.Environ.Map.init(a);
    defer managed.deinit();
    try managed.put("MATCHA_LOOP_ID", "loop-1");
    try std.testing.expect((try startSession(a, io, &store, harness_codex, "managed", empty_cwd, 5, &managed, null)) == null);

    var direct = std.process.Environ.Map.init(a);
    defer direct.deinit();
    try std.testing.expect((try startSession(a, io, &store, harness_codex, "empty", empty_cwd, 5, &direct, null)) == null);

    const managed_path = try statePathAlloc(a, state_root, harness_codex, "managed");
    defer a.free(managed_path);
    const empty_path = try statePathAlloc(a, state_root, harness_codex, "empty");
    defer a.free(empty_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, managed_path, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, empty_path, .{}));
}

fn testStateStore(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, io: std.Io, name: []const u8) !StateStore {
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
    defer allocator.free(root);
    return StateStore.init(allocator, io, root);
}

fn readTestState(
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

test "submission deduplicates stable turn IDs and advances one count" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();

    try std.testing.expect(try store.activate(harness_codex, "session-one", "/project", 5));

    var turn: u32 = 1;
    while (turn <= 5) : (turn += 1) {
        const id = try std.fmt.allocPrint(a, "turn-{d}", .{turn});
        defer a.free(id);
        try std.testing.expectEqual(SubmitResult.none, try store.submit(harness_codex, "session-one", id));
    }

    try std.testing.expectEqual(SubmitResult.reminder, try store.submit(harness_codex, "session-one", "turn-6"));
    try std.testing.expectEqual(SubmitResult.neutral, try store.submit(harness_codex, "session-one", "turn-6"));

    var state = try readTestState(a, io, store.root, harness_codex, "session-one");
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 6), state.value.submissions);
    try std.testing.expectEqualStrings("turn-6", state.value.last_turn_id.?);

    turn = 7;
    while (turn <= 11) : (turn += 1) {
        const id = try std.fmt.allocPrint(a, "turn-{d}", .{turn});
        defer a.free(id);
        const expected: SubmitResult = if (turn == 11) .reminder else .none;
        try std.testing.expectEqual(expected, try store.submit(harness_codex, "session-one", id));
    }
}

test "submission without an activation stays neutral" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();

    try std.testing.expectEqual(SubmitResult.neutral, try store.submit(harness_codex, "absent", "turn-1"));
    const file_path = try statePathAlloc(a, store.root, harness_codex, "absent");
    defer a.free(file_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, file_path, .{}));
    try std.testing.expectError(error.InvalidTurnId, store.submit(harness_codex, "absent", ""));
}

test "legacy session state without interval falls back to the default" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();

    const file_path = try statePathAlloc(a, store.root, harness_codex, "legacy");
    defer a.free(file_path);
    const parent = std.fs.path.dirname(file_path) orelse ".";
    try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = file_path,
        .data = "{\"harness\":\"codex\",\"session_id\":\"legacy\",\"cwd\":\"/project\"}",
    });

    var turn: u32 = 1;
    while (turn <= 5) : (turn += 1) {
        const id = try std.fmt.allocPrint(a, "legacy-turn-{d}", .{turn});
        defer a.free(id);
        try std.testing.expectEqual(SubmitResult.none, try store.submit(harness_codex, "legacy", id));
    }
    try std.testing.expectEqual(SubmitResult.reminder, try store.submit(harness_codex, "legacy", "legacy-turn-6"));

    var state = try readTestState(a, io, store.root, harness_codex, "legacy");
    defer state.deinit();
    try std.testing.expectEqual(etiquette.default_reminder_every, state.value.interval);
    try std.testing.expectEqual(@as(u64, 0), state.value.transcript_offset);
    try std.testing.expectEqual(@as(u64, 0), state.value.transcript_user_inputs);
    try std.testing.expect(!state.value.transcript_discarding_long_line);
}

test "agy observation stores the cursor and deduplicates one user turn" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();
    try std.testing.expect(try store.activate(harness_agy, "conversation", "/project", 5));

    const empty = (try store.cursorSnapshot(harness_agy, "conversation")).?;
    try std.testing.expect(empty.active);
    try std.testing.expectEqual(@as(u64, 0), empty.cursor.offset);

    const first = AgyObservation{
        .cursor = .{ .offset = 100, .records = 2, .user_inputs = 1 },
        .turn_id = "user-1",
    };
    try std.testing.expectEqual(SubmitResult.none, try store.recordAgyObservation(harness_agy, "conversation", first));

    // A later invocation in the same user turn never submits again.
    const replay = AgyObservation{
        .cursor = .{ .offset = 160, .records = 3, .user_inputs = 1 },
        .turn_id = "user-1",
    };
    try std.testing.expectEqual(SubmitResult.neutral, try store.recordAgyObservation(harness_agy, "conversation", replay));

    // The second user turn submits, but a stale cursor scan is ignored.
    const second = AgyObservation{
        .cursor = .{ .offset = 220, .records = 5, .user_inputs = 2 },
        .turn_id = "user-2",
    };
    try std.testing.expectEqual(SubmitResult.none, try store.recordAgyObservation(harness_agy, "conversation", second));
    try std.testing.expectEqual(SubmitResult.neutral, try store.recordAgyObservation(harness_agy, "conversation", .{
        .cursor = .{ .offset = 120, .records = 3, .user_inputs = 1 },
    }));

    var state = try readTestState(a, io, store.root, harness_agy, "conversation");
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 2), state.value.submissions);
    try std.testing.expectEqualStrings("user-2", state.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u64, 220), state.value.transcript_offset);
    try std.testing.expectEqual(@as(u64, 5), state.value.transcript_records);
    try std.testing.expectEqual(@as(u64, 2), state.value.transcript_user_inputs);
}

test "agy observation reminds on the third and fifth turns at interval two" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();
    try std.testing.expect(try store.activate(harness_agy, "conversation", "/project", 2));

    var turn: u64 = 1;
    while (turn <= 5) : (turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "user-{d}", .{turn});
        defer a.free(turn_id);
        const expected: SubmitResult = if (turn == 3 or turn == 5) .reminder else .none;
        const observation = AgyObservation{
            .cursor = .{ .offset = turn * 100, .records = turn, .user_inputs = turn },
            .turn_id = turn_id,
        };
        try std.testing.expectEqual(expected, try store.recordAgyObservation(harness_agy, "conversation", observation));
    }

    // Ending after the fifth turn produces no sixth submission.
    try std.testing.expectEqual(SubmitResult.neutral, try store.recordAgyObservation(harness_agy, "conversation", .{
        .cursor = .{ .offset = 600, .records = 7, .user_inputs = 5 },
    }));

    var state = try readTestState(a, io, store.root, harness_agy, "conversation");
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 5), state.value.submissions);
    try std.testing.expectEqual(@as(u64, 600), state.value.transcript_offset);
}

test "agy observation without activation or with a truncation stays safe" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();

    try std.testing.expectEqual(SubmitResult.neutral, try store.recordAgyObservation(harness_agy, "absent", .{
        .cursor = .{ .offset = 10 },
        .turn_id = "user-1",
    }));
    try std.testing.expect((try store.cursorSnapshot(harness_agy, "absent")) == null);

    try std.testing.expect(try store.activate(harness_agy, "rotated", "/project", 5));
    try std.testing.expectEqual(SubmitResult.none, try store.recordAgyObservation(harness_agy, "rotated", .{
        .cursor = .{ .offset = 500, .records = 9, .user_inputs = 3 },
        .turn_id = "user-3",
    }));
    try std.testing.expectEqual(SubmitResult.neutral, try store.recordAgyObservation(harness_agy, "rotated", .{
        .cursor = .{ .offset = 40, .records = 1, .user_inputs = 1 },
        .truncated = true,
    }));

    var state = try readTestState(a, io, store.root, harness_agy, "rotated");
    defer state.deinit();
    try std.testing.expectEqual(@as(u64, 40), state.value.transcript_offset);
    try std.testing.expectEqual(@as(u32, 1), state.value.submissions);
}

test "state lock is exclusive and released after a submission" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try testStateStore(a, &tmp, io, "state");
    defer store.deinit();

    try std.testing.expect(try store.activate(harness_codex, "locked", "/project", 5));
    const file_path = try statePathAlloc(a, store.root, harness_codex, "locked");
    defer a.free(file_path);
    const lock_path = try std.fmt.allocPrint(a, "{s}.lock", .{file_path});
    defer a.free(lock_path);

    const held = try std.Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    var held_open = true;
    defer if (held_open) held.close(io);
    try std.testing.expectError(error.WouldBlock, std.Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }));
    held.close(io);
    held_open = false;

    const released = try std.Io.Dir.cwd().createFile(io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    released.close(io);

    try std.testing.expectEqual(SubmitResult.none, try store.submit(harness_codex, "locked", "turn-1"));
}

const ConcurrentSubmission = struct {
    store: *const StateStore,
    turn_id: []const u8,
    result: ?SubmitResult = null,
    failure: ?anyerror = null,

    fn run(self: *ConcurrentSubmission) void {
        self.result = self.store.submit(harness_codex, "concurrent", self.turn_id) catch |err| {
            self.failure = err;
            return;
        };
    }
};

test "concurrent updates against a temp state directory preserve every count" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/state", .{tmp.sub_path});
    defer a.free(root);
    var store = try StateStore.init(std.heap.page_allocator, io, root);
    defer store.deinit();
    try std.testing.expect(try store.activate(harness_codex, "concurrent", "/project", 5));

    const count = 20;
    var ids: [count][]u8 = undefined;
    var work: [count]ConcurrentSubmission = undefined;
    var threads: [count]std.Thread = undefined;
    var spawned: usize = 0;
    var ids_created: usize = 0;
    defer {
        for (threads[0..spawned]) |thread| thread.join();
        for (ids[0..ids_created]) |id| a.free(id);
    }

    for (0..count) |index| {
        ids[index] = try std.fmt.allocPrint(a, "concurrent-{d}", .{index});
        ids_created += 1;
        work[index] = .{ .store = &store, .turn_id = ids[index] };
        threads[index] = try std.Thread.spawn(.{}, ConcurrentSubmission.run, .{&work[index]});
        spawned += 1;
    }
    for (threads) |thread| thread.join();
    spawned = 0;

    var reminders: usize = 0;
    for (work) |item| {
        try std.testing.expect(item.failure == null);
        if (item.result) |result| {
            if (result == .reminder) reminders += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), reminders);

    var state = try readTestState(a, io, store.root, harness_codex, "concurrent");
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, count), state.value.submissions);
}
