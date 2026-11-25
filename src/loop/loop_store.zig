const std = @import("std");
pub const etiquette = @import("../etiquette/etiquette.zig");
const path = @import("../path.zig");
pub const options = @import("loop_options.zig");

pub const LoopStatus = enum { active, verifying, complete, paused, blocked, budget_limited };

pub const max_blocked_strikes: u8 = 50;

pub const LoopState = struct {
    schema_version: u32 = 1,
    id: []const u8,
    status: LoopStatus = .active,
    backend: options.BackendKind,
    backend_bin: ?[]const u8 = null,
    verifier_backend: ?options.BackendKind = null,
    verifier_override_present: bool = false,
    verifier_options: options.VerifierOptions = .{},
    separate_verifier_settings: bool = false,
    verify_enabled: bool = true,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    env: []const options.EnvEntry = &.{},
    path_prepend: []const []const u8 = &.{},
    output_mode: options.OutputMode = .live,
    log_dir: ?[]const u8 = null,
    last_invocation_id: ?[]const u8 = null,
    yolo: bool = false,
    sandbox: ?options.SandboxPolicy = null,
    policy_validation_enabled: bool = false,
    cwd: []const u8,
    objective: []const u8,
    worker_session_id: ?[]const u8 = null,
    turns_completed: u32 = 0,
    etiquette_active: bool = false,
    etiquette_initialized: bool = false,
    etiquette_interval: u32 = etiquette.default_reminder_every,
    etiquette_submissions: u32 = 0,
    tokens_used: u64 = 0,
    max_turns: ?u32 = null,
    token_budget: ?u64 = null,
    timeout_seconds: ?u64 = null,
    started_at_ms: u64,
    updated_at_ms: u64,
    blocked_strikes: u8 = 0,
    last_blocker_summary: ?[]const u8 = null,
    last_verifier_feedback: ?[]const u8 = null,
    completion_summary: ?[]const u8 = null,
    last_audit_failure: ?[]const u8 = null,
    objective_update_pending: bool = false,
    extra_args: []const []const u8 = &.{},
};

pub const TurnRole = enum { worker, verifier };
pub const TurnOutcome = enum { continued, complete, blocked, verifier_pass, verifier_fail, @"error" };

pub const TurnRecord = struct {
    turn: u32,
    role: TurnRole,
    backend: options.BackendKind,
    session_id: ?[]const u8 = null,
    tokens_delta: u64 = 0,
    duration_ms: u64 = 0,
    outcome: TurnOutcome,
    summary: []const u8 = "",
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, root_override: ?[]const u8) !Store {
        const root = if (root_override) |value|
            try allocator.dupe(u8, value)
        else
            try path.expandHomePath(allocator, "~/.matcha/loops");
        return .{ .allocator = allocator, .io = io, .root = root };
    }

    pub fn deinit(self: *Store) void {
        self.allocator.free(self.root);
    }

    fn ensureRoot(self: *const Store) !std.Io.Dir {
        try std.Io.Dir.cwd().createDirPath(self.io, self.root);
        if (std.Io.Dir.path.isAbsolute(self.root))
            return std.Io.Dir.openDirAbsolute(self.io, self.root, .{ .iterate = true });
        return std.Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true });
    }

    pub fn createLoop(self: *const Store, initial: LoopState) !void {
        if (!validLoopId(initial.id)) return error.InvalidLoopId;
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        try root_dir.createDir(self.io, initial.id, .default_dir);
        try self.saveState(initial);
    }

    pub fn generateLoopId(self: *const Store) ![]const u8 {
        const timestamp = std.Io.Clock.real.now(self.io).toMilliseconds();
        var random_bytes: [2]u8 = undefined;
        self.io.random(&random_bytes);
        const random_value = std.mem.readInt(u16, &random_bytes, .big);
        return std.fmt.allocPrint(self.allocator, "{x}-{x:0>4}", .{ @as(u64, @intCast(@max(0, timestamp))), random_value });
    }

    pub fn saveState(self: *const Store, state: LoopState) !void {
        if (!validLoopId(state.id)) return error.InvalidLoopId;
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        var loop_dir = try root_dir.openDir(self.io, state.id, .{});
        defer loop_dir.close(self.io);

        const encoded = try std.json.Stringify.valueAlloc(self.allocator, state, .{});
        defer self.allocator.free(encoded);
        const tmp = try loop_dir.createFile(self.io, "state.json.tmp", .{ .truncate = true });
        var tmp_open = true;
        defer if (tmp_open) tmp.close(self.io);
        try tmp.writeStreamingAll(self.io, encoded);
        try tmp.sync(self.io);
        tmp.close(self.io);
        tmp_open = false;
        try std.Io.Dir.rename(loop_dir, "state.json.tmp", loop_dir, "state.json", self.io);
    }

    pub fn loadState(self: *const Store, id: []const u8) !std.json.Parsed(LoopState) {
        if (!validLoopId(id)) return error.InvalidLoopId;
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        const file_path = try std.fmt.allocPrint(self.allocator, "{s}/state.json", .{id});
        defer self.allocator.free(file_path);
        const bytes = try root_dir.readFileAlloc(self.io, file_path, self.allocator, .limited(16 * 1024 * 1024));
        defer self.allocator.free(bytes);
        var parsed = try std.json.parseFromSlice(LoopState, self.allocator, bytes, .{ .allocate = .alloc_always });
        if (parsed.value.schema_version == 0 or parsed.value.schema_version > 2) {
            parsed.deinit();
            return error.UnsupportedStateVersion;
        }
        return parsed;
    }

    pub fn appendTurnLog(self: *const Store, id: []const u8, record: TurnRecord) !void {
        if (!validLoopId(id)) return error.InvalidLoopId;
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        var loop_dir = try root_dir.openDir(self.io, id, .{});
        defer loop_dir.close(self.io);

        const json = try std.json.Stringify.valueAlloc(self.allocator, record, .{});
        defer self.allocator.free(json);
        const line = try std.mem.concat(self.allocator, u8, &.{ json, "\n" });
        defer self.allocator.free(line);

        const file = try loop_dir.createFile(self.io, "turns.jsonl", .{ .truncate = false });
        defer file.close(self.io);
        const stat = try loop_dir.statFile(self.io, "turns.jsonl", .{});
        try file.writePositionalAll(self.io, line, stat.size);
    }

    pub fn resolveLatestLoopId(self: *const Store) !?[]const u8 {
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        var iterator = root_dir.iterate();
        var latest: ?[]const u8 = null;
        errdefer if (latest) |id| self.allocator.free(id);
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory or !validLoopId(entry.name)) continue;
            if (latest == null or std.mem.order(u8, entry.name, latest.?) == .gt) {
                const replacement = try self.allocator.dupe(u8, entry.name);
                if (latest) |old| self.allocator.free(old);
                latest = replacement;
            }
        }
        return latest;
    }

    pub fn listLoopIds(self: *const Store) ![][]const u8 {
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        var ids: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (ids.items) |id| self.allocator.free(id);
            ids.deinit(self.allocator);
        }
        var iterator = root_dir.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory or !validLoopId(entry.name)) continue;
            const id = try self.allocator.dupe(u8, entry.name);
            ids.append(self.allocator, id) catch |err| {
                self.allocator.free(id);
                return err;
            };
        }
        std.mem.sort([]const u8, ids.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        return ids.toOwnedSlice(self.allocator);
    }

    pub fn readRecentTurnLog(self: *const Store, id: []const u8, max_lines: usize) ![]const u8 {
        if (!validLoopId(id)) return error.InvalidLoopId;
        if (max_lines == 0) return self.allocator.dupe(u8, "");
        var root_dir = try self.ensureRoot();
        defer root_dir.close(self.io);
        var loop_dir = try root_dir.openDir(self.io, id, .{});
        defer loop_dir.close(self.io);
        const file = try loop_dir.openFile(self.io, "turns.jsonl", .{});
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        const read_limit: u64 = 128 * 1024;
        const start = if (stat.size > read_limit) stat.size - read_limit else 0;
        const length: usize = @intCast(stat.size - start);
        const bytes = try self.allocator.alloc(u8, length);
        defer self.allocator.free(bytes);
        const read = try file.readPositionalAll(self.io, bytes, start);
        const content = bytes[0..read];
        var line_start: usize = 0;
        if (start != 0) {
            if (std.mem.indexOfScalar(u8, content, '\n')) |newline| line_start = newline + 1 else return self.allocator.dupe(u8, "");
        }
        var boundaries: usize = 0;
        var index = content.len;
        var selected = line_start;
        while (index > line_start) {
            index -= 1;
            if (content[index] == '\n' and index + 1 < content.len) {
                boundaries += 1;
                if (boundaries == max_lines) {
                    selected = index + 1;
                    break;
                }
            }
        }
        return self.allocator.dupe(u8, content[selected..]);
    }
};

pub fn validLoopId(id: []const u8) bool {
    if (id.len < 3 or id.len > 32) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}
