const std = @import("std");

const etiquette = @import("etiquette.zig");
const path = @import("path.zig");

/// Maximum opaque session identifier bytes accepted before encoding.
pub const max_session_id_bytes: usize = 96;

pub const harness_codex = "codex";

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
    submissions: u32 = 0,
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
    ) !bool {
        const file_path = try statePathAlloc(self.allocator, self.root, harness, session_id);
        defer self.allocator.free(file_path);

        const encoded = try std.json.Stringify.valueAlloc(self.allocator, SessionState{
            .harness = harness,
            .session_id = session_id,
            .cwd = cwd,
        }, .{});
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
};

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
    environment: *const std.process.Environ.Map,
    diagnostics: ?*std.Io.Writer,
) !?[]u8 {
    if (isManagedChild(environment)) return null;
    if (try store.hasSession(harness, session_id)) return null;

    const block = try etiquette.loadBlock(allocator, io, cwd, diagnostics) orelse return null;
    errdefer allocator.free(block);

    if (!try store.activate(harness, session_id, cwd)) {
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
    try std.testing.expect(try store.activate(harness_codex, "session-one", "/project one"));
    try std.testing.expect(try store.hasSession(harness_codex, "session-one"));
    try std.testing.expect(!try store.activate(harness_codex, "session-one", "/project two"));

    const file_path = try statePathAlloc(a, root, harness_codex, "session-one");
    defer a.free(file_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(16 * 1024));
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(SessionState, a, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("/project one", parsed.value.cwd);
    try std.testing.expectEqual(@as(u32, 0), parsed.value.submissions);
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
    try std.testing.expect((try startSession(a, io, &store, harness_codex, "managed", empty_cwd, &managed, null)) == null);

    var direct = std.process.Environ.Map.init(a);
    defer direct.deinit();
    try std.testing.expect((try startSession(a, io, &store, harness_codex, "empty", empty_cwd, &direct, null)) == null);

    const managed_path = try statePathAlloc(a, state_root, harness_codex, "managed");
    defer a.free(managed_path);
    const empty_path = try statePathAlloc(a, state_root, harness_codex, "empty");
    defer a.free(empty_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, managed_path, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, empty_path, .{}));
}
