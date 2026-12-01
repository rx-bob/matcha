const std = @import("std");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const signals_config = @import("config.zig");
const signals_schema = @import("schema.zig");

pub const max_log_bytes: usize = 16 * 1024 * 1024;
pub const max_commit_files: usize = 50;
pub const max_peers_per_file: usize = 3;
pub const max_path_bytes: usize = 1024;
pub const shallow_output_bytes: usize = 4 * 1024;
pub const stderr_tail_bytes: usize = 16 * 1024;
pub const stream_chunk_bytes: usize = 16 * 1024;
pub const record_separator: u8 = 0x1e;
pub const rename_marker = " => ";

const noise_peer_basenames = [_][]const u8{
    "bun.lockb",
    "Cargo.lock",
    "composer.lock",
    "Gemfile.lock",
    "go.sum",
    "package-lock.json",
    "pnpm-lock.yaml",
    "Podfile.lock",
    "poetry.lock",
    "uv.lock",
    "yarn.lock",
};

const noise_peer_prefixes = [_][]const u8{
    ".zig-cache/",
    "dist/",
    "node_modules/",
    "target/",
    "vendor/",
};

const noise_peer_segments = [_][]const u8{
    "/.zig-cache/",
    "/dist/",
    "/node_modules/",
    "/target/",
    "/vendor/",
};

const noise_peer_suffixes = [_][]const u8{
    ".lock",
    ".map",
    ".min.css",
    ".min.js",
};

pub const ChurnEntry = struct {
    path: []const u8,
    touches: u32,
    isHotspot: bool,
};

pub const Result = struct {
    arena: *std.heap.ArenaAllocator,
    history_available: bool = false,
    truncated: bool = false,
    churn: []const ChurnEntry = &.{},
    missing_co_changes: []const signals_schema.MissingCoChange = &.{},

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        std.debug.assert(self.arena.child_allocator.ptr == allocator.ptr);
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const Request = struct {
    repo_root: []const u8,
    base_sha: []const u8,
    changed_paths: []const []const u8,
    config: signals_config.ReviewConfig = .{},
    git_program: []const u8 = "git",
    git_runner: review_git.GitRunner = default_runner,
};

pub const default_runner: review_git.GitRunner = .{ .runFn = runCappedGit };

pub fn analyze(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) !Result {
    std.debug.assert(request.repo_root.len > 0);
    std.debug.assert(request.base_sha.len > 0);
    std.debug.assert(request.git_program.len > 0);
    std.debug.assert(request.config.history.days > 0);
    std.debug.assert(request.config.history.max_commits > 0);
    std.debug.assert(request.config.thresholds.co_change_min_confidence_pct <= 100);
    std.debug.assert(request.changed_paths.len <= review_schema.max_records);

    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    var result: Result = .{ .arena = arena };
    errdefer result.deinit(allocator);
    const a = arena.allocator();
    if (request.changed_paths.len == 0) return result;
    if (!try historyAvailable(request, a, io)) return result;

    var changed_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer changed_index.deinit(a);
    const changed_paths = try uniquePathsAlloc(a, &changed_index, request.changed_paths);

    const arguments = try logArgumentsAlloc(a, request);
    const log = request.git_runner.run(
        a,
        io,
        request.git_program,
        request.repo_root,
        arguments,
        max_log_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return result,
    };
    result.history_available = true;
    result.truncated = log.len >= max_log_bytes;

    const scanned = try scanLogAlloc(
        a,
        log,
        result.truncated,
        changed_paths,
        &changed_index,
    );
    defer releaseCoChanges(a, scanned.co_changes);
    result.churn = try churnAlloc(a, changed_paths, scanned.touches, request.config.thresholds);
    result.missing_co_changes = try coChangeEntriesAlloc(
        a,
        changed_paths,
        scanned.co_changes,
        scanned.touches,
        request.config.thresholds,
    );
    return result;
}

const ScannedLog = struct {
    touches: []const u32,
    co_changes: []std.StringHashMapUnmanaged(u32),
};

fn scanLogAlloc(
    allocator: std.mem.Allocator,
    log: []const u8,
    truncated: bool,
    changed_paths: []const []const u8,
    changed_index: *const std.StringHashMapUnmanaged(u32),
) !ScannedLog {
    std.debug.assert(changed_paths.len == changed_index.count());
    const touches = try allocator.alloc(u32, changed_paths.len);
    errdefer allocator.free(touches);
    @memset(touches, 0);
    const markers = try allocator.alloc(u32, changed_paths.len);
    errdefer allocator.free(markers);
    @memset(markers, 0);
    const co_changes = try allocator.alloc(std.StringHashMapUnmanaged(u32), changed_paths.len);
    errdefer allocator.free(co_changes);
    for (co_changes) |*map| map.* = .empty;
    errdefer releaseCoChanges(allocator, co_changes);

    var scan: Scan = .{
        .allocator = allocator,
        .changed_index = changed_index,
        .touches = touches,
        .markers = markers,
        .co_changes = co_changes,
    };
    defer scan.deinit();
    try scan.consume(boundedLog(log), truncated);
    allocator.free(markers);
    return .{ .touches = touches, .co_changes = co_changes };
}

fn releaseCoChanges(
    allocator: std.mem.Allocator,
    co_changes: []std.StringHashMapUnmanaged(u32),
) void {
    for (co_changes) |*map| map.deinit(allocator);
}

fn uniquePathsAlloc(
    allocator: std.mem.Allocator,
    index: *std.StringHashMapUnmanaged(u32),
    paths: []const []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    std.debug.assert(paths.len <= review_schema.max_records);
    var unique: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer unique.deinit(allocator);
    try unique.ensureTotalCapacity(allocator, paths.len);
    for (paths) |path| {
        std.debug.assert(path.len > 0);
        if (index.contains(path)) continue;
        const owned = try allocator.dupe(u8, path);
        try index.put(allocator, owned, @intCast(unique.items.len));
        unique.appendAssumeCapacity(owned);
    }
    std.debug.assert(index.count() == unique.items.len);
    return unique.items;
}

fn historyAvailable(request: Request, allocator: std.mem.Allocator, io: std.Io) !bool {
    const output = request.git_runner.run(
        allocator,
        io,
        request.git_program,
        request.repo_root,
        &.{ "rev-parse", "--is-shallow-repository" },
        shallow_output_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer allocator.free(output);
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    return !std.mem.eql(u8, trimmed, "true");
}

fn logArgumentsAlloc(allocator: std.mem.Allocator, request: Request) ![]const []const u8 {
    std.debug.assert(request.config.history.days > 0);
    std.debug.assert(request.config.history.max_commits > 0);
    const since = try std.fmt.allocPrint(
        allocator,
        "--since={d}.days.ago",
        .{request.config.history.days},
    );
    const limit = try std.fmt.allocPrint(allocator, "{d}", .{request.config.history.max_commits});
    return allocator.dupe([]const u8, &.{
        "log",
        "--no-merges",
        "--name-only",
        "--format=%x1e",
        "-n",
        limit,
        since,
        request.base_sha,
    });
}

fn boundedLog(log: []const u8) []const u8 {
    if (log.len <= max_log_bytes) return log;
    return log[0..max_log_bytes];
}

const Scan = struct {
    allocator: std.mem.Allocator,
    changed_index: *const std.StringHashMapUnmanaged(u32),
    touches: []u32,
    markers: []u32,
    co_changes: []std.StringHashMapUnmanaged(u32),
    touched: std.ArrayListUnmanaged(u32) = .empty,
    record_paths: std.StringHashMapUnmanaged(void) = .empty,
    peers: [max_commit_files][]const u8 = undefined,
    peer_count: usize = 0,
    file_count: usize = 0,
    record: u32 = 1,

    fn deinit(self: *Scan) void {
        std.debug.assert(self.peer_count <= max_commit_files);
        self.touched.deinit(self.allocator);
        self.record_paths.deinit(self.allocator);
    }

    fn consume(self: *Scan, log: []const u8, truncated: bool) !void {
        std.debug.assert(self.record > 0);
        const effective = if (truncated) completeRecords(log) else log;
        var records = std.mem.splitScalar(u8, effective, record_separator);
        while (records.next()) |record| {
            try self.consumeRecord(record);
        }
    }

    fn consumeRecord(self: *Scan, record: []const u8) !void {
        std.debug.assert(self.peer_count <= max_commit_files);
        var lines = std.mem.splitScalar(u8, record, '\n');
        while (lines.next()) |raw| {
            const line = trimCarriageReturn(raw);
            if (line.len == 0) continue;
            try self.consumePath(line);
        }
        try self.finishRecord();
    }

    fn consumePath(self: *Scan, line: []const u8) !void {
        std.debug.assert(line.len > 0);
        const unquoted = try decodePathAlloc(self.allocator, line);
        const path = try renameTargetAlloc(self.allocator, unquoted);
        if (path.len == 0 or path.len > max_path_bytes) return;
        if (try self.duplicatePath(path)) return;
        self.file_count +|= 1;
        if (self.changed_index.get(path)) |position| {
            std.debug.assert(self.markers[position] != self.record);
            self.markers[position] = self.record;
            self.touches[position] +|= 1;
            try self.touched.append(self.allocator, position);
            return;
        }
        if (self.file_count > max_commit_files) return;
        if (isNoisePeer(path)) return;
        std.debug.assert(self.peer_count < max_commit_files);
        self.peers[self.peer_count] = path;
        self.peer_count += 1;
    }

    fn duplicatePath(self: *Scan, path: []const u8) !bool {
        std.debug.assert(path.len > 0);
        if (self.file_count > max_commit_files) return false;
        const entry = try self.record_paths.getOrPut(self.allocator, path);
        return entry.found_existing;
    }

    fn finishRecord(self: *Scan) !void {
        std.debug.assert(self.peer_count <= max_commit_files);
        const eligible = self.file_count <= max_commit_files and
            self.touched.items.len > 0 and
            self.peer_count > 0;
        if (eligible) {
            for (self.touched.items) |position| {
                std.debug.assert(position < self.co_changes.len);
                var map = &self.co_changes[position];
                for (self.peers[0..self.peer_count]) |peer| {
                    std.debug.assert(peer.len > 0);
                    const entry = try map.getOrPut(self.allocator, peer);
                    if (!entry.found_existing) entry.value_ptr.* = 0;
                    entry.value_ptr.* +|= 1;
                }
            }
        }
        self.touched.clearRetainingCapacity();
        self.record_paths.clearRetainingCapacity();
        self.peer_count = 0;
        self.file_count = 0;
        self.record +|= 1;
    }
};

fn trimCarriageReturn(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

fn completeRecords(log: []const u8) []const u8 {
    std.debug.assert(log.len <= max_log_bytes);
    const last = std.mem.lastIndexOfScalar(u8, log, record_separator) orelse return log[0..0];
    return log[0..last];
}

fn churnAlloc(
    allocator: std.mem.Allocator,
    changed_paths: []const []const u8,
    touches: []const u32,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error![]const ChurnEntry {
    std.debug.assert(changed_paths.len == touches.len);
    const churn = try allocator.alloc(ChurnEntry, changed_paths.len);
    for (changed_paths, touches, churn) |path, count, *entry| {
        std.debug.assert(path.len > 0);
        entry.* = .{
            .path = path,
            .touches = count,
            .isHotspot = count >= thresholds.hotspot_touches,
        };
    }
    return churn;
}

const PeerCandidate = struct {
    path: []const u8,
    count: u32,
    confidence: u8,
};

fn coChangeEntriesAlloc(
    allocator: std.mem.Allocator,
    changed_paths: []const []const u8,
    co_changes: []std.StringHashMapUnmanaged(u32),
    touches: []const u32,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error![]const signals_schema.MissingCoChange {
    std.debug.assert(changed_paths.len == co_changes.len);
    std.debug.assert(changed_paths.len == touches.len);
    std.debug.assert(thresholds.co_change_min_confidence_pct <= 100);

    var candidates: std.ArrayListUnmanaged(PeerCandidate) = .empty;
    defer candidates.deinit(allocator);
    var entries: std.ArrayListUnmanaged(signals_schema.MissingCoChange) = .empty;
    errdefer entries.deinit(allocator);

    for (changed_paths, co_changes, touches) |path, map, total| {
        if (total < thresholds.co_change_min_commits) continue;
        candidates.clearRetainingCapacity();
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            std.debug.assert(entry.key_ptr.len > 0);
            const count = entry.value_ptr.*;
            if (count < thresholds.co_change_min_commits) continue;
            if (count > total) continue;
            const confidence = (@as(u64, count) * 100) / total;
            if (confidence < thresholds.co_change_min_confidence_pct) continue;
            std.debug.assert(confidence <= 100);
            try candidates.append(allocator, .{
                .path = entry.key_ptr.*,
                .count = count,
                .confidence = @intCast(confidence),
            });
        }
        if (candidates.items.len == 0) continue;
        std.mem.sort(PeerCandidate, candidates.items, {}, peerCandidateLessThan);
        const take = @min(candidates.items.len, max_peers_per_file);
        for (candidates.items[0..take]) |candidate| {
            std.debug.assert(candidate.count <= total);
            try entries.append(allocator, .{
                .changedPath = path,
                .expectedPath = candidate.path,
                .confidencePct = candidate.confidence,
                .coChangeCount = candidate.count,
                .totalTouches = total,
            });
        }
    }
    return entries.toOwnedSlice(allocator);
}

fn peerCandidateLessThan(_: void, left: PeerCandidate, right: PeerCandidate) bool {
    std.debug.assert(left.path.len > 0);
    std.debug.assert(right.path.len > 0);
    if (left.confidence != right.confidence) return left.confidence > right.confidence;
    if (left.count != right.count) return left.count > right.count;
    return std.mem.lessThan(u8, left.path, right.path);
}

fn decodePathAlloc(
    allocator: std.mem.Allocator,
    raw: []const u8,
) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(raw.len > 0);
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return raw;
    const end = raw.len - 1;
    var decoded: std.ArrayListUnmanaged(u8) = .empty;
    errdefer decoded.deinit(allocator);
    try decoded.ensureTotalCapacity(allocator, raw.len - 2);
    var position: usize = 1;
    while (position < end) {
        const byte = raw[position];
        if (byte != '\\') {
            try decoded.append(allocator, byte);
            position += 1;
            continue;
        }
        position += 1;
        if (position >= end) break;
        const escape = raw[position];
        if (escapedByte(escape)) |value| {
            try decoded.append(allocator, value);
            position += 1;
            continue;
        }
        if (escape >= '0' and escape <= '7') {
            var value: u32 = 0;
            var digits: usize = 0;
            while (digits < 3 and position < end and isOctalDigit(raw[position])) {
                value = value * 8 + (raw[position] - '0');
                position += 1;
                digits += 1;
            }
            try decoded.append(allocator, @intCast(value & 0xff));
            continue;
        }
        try decoded.append(allocator, escape);
        position += 1;
    }
    return decoded.toOwnedSlice(allocator);
}

fn escapedByte(escape: u8) ?u8 {
    return switch (escape) {
        'a' => 0x07,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        '\\' => '\\',
        '"' => '"',
        else => null,
    };
}

fn isOctalDigit(byte: u8) bool {
    return byte >= '0' and byte <= '7';
}

fn renameTargetAlloc(
    allocator: std.mem.Allocator,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(path.len > 0);
    const arrow = std.mem.indexOf(u8, path, rename_marker) orelse return path;
    const target_start = arrow + rename_marker.len;
    const open_brace = std.mem.lastIndexOfScalar(u8, path[0..arrow], '{');
    if (open_brace) |brace| {
        const close = std.mem.indexOfScalarPos(u8, path, target_start, '}') orelse
            return path[target_start..];
        if (close < target_start) return path[target_start..];
        return std.mem.concat(allocator, u8, &.{
            path[0..brace],
            path[target_start..close],
            path[close + 1 ..],
        });
    }
    return path[target_start..];
}

fn isNoisePeer(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    const base = std.fs.path.basename(path);
    for (noise_peer_basenames) |name| {
        if (std.mem.eql(u8, base, name)) return true;
    }
    for (noise_peer_prefixes) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    for (noise_peer_segments) |segment| {
        if (std.mem.indexOf(u8, path, segment) != null) return true;
    }
    for (noise_peer_suffixes) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return true;
    }
    return false;
}

fn runCappedGit(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    limit: usize,
) anyerror![]u8 {
    std.debug.assert(argv.len > 0);
    std.debug.assert(cwd.len > 0);
    std.debug.assert(limit > 0);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.GitFailed,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitFailed,
    };
    var reaped = false;
    defer if (!reaped) child.kill(io);

    var reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var readers: std.Io.File.MultiReader = undefined;
    readers.init(allocator, io, reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(allocator);
    const truncated = try drainCapped(allocator, &readers, limit, &captured);

    if (truncated) {
        child.kill(io);
        reaped = true;
        return captured.toOwnedSlice(allocator);
    }

    const term = child.wait(io) catch return error.GitFailed;
    reaped = true;
    readers.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitFailed,
    };
    if (!term.success()) return error.GitFailed;
    return captured.toOwnedSlice(allocator);
}

fn drainCapped(
    allocator: std.mem.Allocator,
    readers: *std.Io.File.MultiReader,
    limit: usize,
    captured: *std.ArrayList(u8),
) anyerror!bool {
    std.debug.assert(limit > 0);
    std.debug.assert(captured.items.len <= limit);
    const stdout_reader = readers.reader(0);
    const stderr_reader = readers.reader(1);
    while (true) {
        readers.fill(stream_chunk_bytes, .none) catch |err| switch (err) {
            error.EndOfStream => return false,
            else => return error.GitFailed,
        };
        const chunk = stdout_reader.buffered();
        if (chunk.len == 0) {
            stderr_reader.tossBuffered();
            continue;
        }
        const room = limit - captured.items.len;
        if (chunk.len >= room) {
            try captured.appendSlice(allocator, chunk[0..room]);
            return true;
        }
        try captured.appendSlice(allocator, chunk);
        stdout_reader.tossBuffered();
        if (stderr_reader.bufferedLen() > stderr_tail_bytes) {
            stderr_reader.toss(stderr_reader.bufferedLen() - stderr_tail_bytes);
        } else {
            stderr_reader.tossBuffered();
        }
    }
}
