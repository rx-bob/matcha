const std = @import("std");
const home_path = @import("../path.zig");
const nav_index = @import("nav_index.zig");
const scip_compile = @import("scip_compile.zig");
const scip_proto = @import("scip_proto.zig");

pub const max_cached_snapshots: usize = 4;
pub const max_source_file_bytes: usize = 2 * 1024 * 1024;
pub const nav_file_name = "nav.json";
pub const scip_file_name = "index.scip";

pub const ReadBlobError = error{
    InvalidRepoRoot,
    InvalidSha,
    InvalidPath,
    BinaryFile,
    SourceNotFound,
    GitCommandFailed,
    OutOfMemory,
};

pub const Source = struct {
    path: []const u8,
    language: []const u8,
    content: []const u8,
    lineCount: usize,
    truncated: bool,

    pub fn deinit(self: Source, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.content);
    }
};

pub const SideAvailability = struct {
    available: bool = false,
    has_nav_json: bool = false,
    has_scip: bool = false,
    in_memory: bool = false,
};

pub const DualStatus = struct {
    head: SideAvailability = .{},
    base: SideAvailability = .{},
};

const CacheEntry = struct {
    repo_root: []const u8,
    sha: []const u8,
    snapshot: nav_index.Snapshot,
    last_used: u64,

    fn deinit(self: *CacheEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.repo_root);
        allocator.free(self.sha);
        self.snapshot.deinit(allocator);
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    mutex: std.Io.Mutex = .init,
    entries: [max_cached_snapshots]?CacheEntry = @splat(null),
    sequence: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, cache_root: ?[]const u8) !Store {
        const owned_root = if (cache_root) |custom| blk: {
            const trimmed = try normalizeAbsolutePath(custom, error.InvalidCacheRoot);
            break :blk try allocator.dupe(u8, trimmed);
        } else try cacheRootAlloc(allocator);
        std.debug.assert(owned_root.len > 0);
        return .{
            .allocator = allocator,
            .io = io,
            .cache_root = owned_root,
        };
    }

    pub fn deinit(self: *Store) void {
        for (&self.entries) |*slot| {
            if (slot.*) |*entry| {
                entry.deinit(self.allocator);
                slot.* = null;
            }
        }
        self.allocator.free(self.cache_root);
    }

    pub fn definition(
        self: *Store,
        allocator: std.mem.Allocator,
        repo_root: []const u8,
        sha: []const u8,
        path: []const u8,
        line: u32,
        col: u32,
    ) !?nav_index.LocationsResult {
        try validateRelativePath(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const snapshot = (try self.getOrLoadLocked(repo_root, sha)) orelse return null;
        return try snapshot.definition(allocator, path, line, col);
    }

    pub fn references(
        self: *Store,
        allocator: std.mem.Allocator,
        repo_root: []const u8,
        sha: []const u8,
        path: []const u8,
        line: u32,
        col: u32,
    ) !?nav_index.LocationsResult {
        try validateRelativePath(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const snapshot = (try self.getOrLoadLocked(repo_root, sha)) orelse return null;
        return try snapshot.references(allocator, path, line, col);
    }

    pub fn hover(
        self: *Store,
        allocator: std.mem.Allocator,
        repo_root: []const u8,
        sha: []const u8,
        path: []const u8,
        line: u32,
        col: u32,
    ) !?nav_index.HoverResult {
        try validateRelativePath(path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const snapshot = (try self.getOrLoadLocked(repo_root, sha)) orelse return null;
        return try snapshot.hover(allocator, path, line, col);
    }

    pub fn status(
        self: *Store,
        repo_root: []const u8,
        head_sha: ?[]const u8,
        base_sha: ?[]const u8,
    ) !DualStatus {
        const norm_root = try normalizeAbsolutePath(repo_root, error.InvalidRepoRoot);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .head = self.sideAvailabilityLocked(norm_root, head_sha),
            .base = self.sideAvailabilityLocked(norm_root, base_sha),
        };
    }

    pub fn invalidate(self: *Store, repo_root: []const u8, sha: []const u8) !void {
        const norm_root = try normalizeAbsolutePath(repo_root, error.InvalidRepoRoot);
        if (!validSha(sha)) return error.InvalidSha;
        var sha_buf: [64]u8 = undefined;
        const lower_sha = lowercaseSha(&sha_buf, sha);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.findEntryIndexLocked(norm_root, lower_sha)) |idx| {
            self.entries[idx].?.deinit(self.allocator);
            self.entries[idx] = null;
        }
    }

    pub fn isCachedInMemory(self: *Store, repo_root: []const u8, sha: []const u8) !bool {
        const norm_root = try normalizeAbsolutePath(repo_root, error.InvalidRepoRoot);
        if (!validSha(sha)) return error.InvalidSha;
        var sha_buf: [64]u8 = undefined;
        const lower_sha = lowercaseSha(&sha_buf, sha);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.findEntryIndexLocked(norm_root, lower_sha) != null;
    }

    pub fn cachedCount(self: *Store) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.entries) |slot| {
            if (slot != null) count += 1;
        }
        return count;
    }

    fn sideAvailabilityLocked(self: *Store, norm_root: []const u8, sha_opt: ?[]const u8) SideAvailability {
        const sha = sha_opt orelse return .{};
        if (!validSha(sha)) return .{};
        var sha_buf: [64]u8 = undefined;
        const lower_sha = lowercaseSha(&sha_buf, sha);

        const in_memory = self.findEntryIndexLocked(norm_root, lower_sha) != null;
        const dir_path = cacheDirAlloc(self.allocator, self.cache_root, norm_root, lower_sha) catch return .{
            .available = in_memory,
            .in_memory = in_memory,
        };
        defer self.allocator.free(dir_path);

        var dir = std.Io.Dir.openDirAbsolute(self.io, dir_path, .{ .follow_symlinks = false }) catch {
            return .{
                .available = in_memory,
                .in_memory = in_memory,
            };
        };
        defer dir.close(self.io);

        const has_nav_json = fileExists(dir, self.io, nav_file_name);
        const has_scip = fileExists(dir, self.io, scip_file_name);
        return .{
            .available = in_memory or has_nav_json or has_scip,
            .has_nav_json = has_nav_json,
            .has_scip = has_scip,
            .in_memory = in_memory,
        };
    }

    fn findEntryIndexLocked(self: *const Store, norm_root: []const u8, lower_sha: []const u8) ?usize {
        for (self.entries, 0..) |slot, i| {
            const entry = slot orelse continue;
            if (std.mem.eql(u8, entry.repo_root, norm_root) and std.mem.eql(u8, entry.sha, lower_sha)) {
                return i;
            }
        }
        return null;
    }

    fn getOrLoadLocked(self: *Store, repo_root: []const u8, sha: []const u8) !?*const nav_index.Snapshot {
        const norm_root = try normalizeAbsolutePath(repo_root, error.InvalidRepoRoot);
        if (!validSha(sha)) return error.InvalidSha;
        var sha_buf: [64]u8 = undefined;
        const lower_sha = lowercaseSha(&sha_buf, sha);

        if (self.findEntryIndexLocked(norm_root, lower_sha)) |idx| {
            self.sequence += 1;
            self.entries[idx].?.last_used = self.sequence;
            return &self.entries[idx].?.snapshot;
        }

        var loaded = (try loadSnapshotFromCacheAlloc(self.allocator, self.io, self.cache_root, norm_root, lower_sha)) orelse return null;
        errdefer loaded.deinit(self.allocator);

        const owned_root = try self.allocator.dupe(u8, norm_root);
        errdefer self.allocator.free(owned_root);
        const owned_sha = try self.allocator.dupe(u8, lower_sha);
        errdefer self.allocator.free(owned_sha);

        const slot_idx = self.selectSlotLocked();
        if (self.entries[slot_idx]) |*victim| {
            victim.deinit(self.allocator);
            self.entries[slot_idx] = null;
        }

        self.sequence += 1;
        self.entries[slot_idx] = .{
            .repo_root = owned_root,
            .sha = owned_sha,
            .snapshot = loaded,
            .last_used = self.sequence,
        };
        return &self.entries[slot_idx].?.snapshot;
    }

    fn selectSlotLocked(self: *const Store) usize {
        var lru_idx: usize = 0;
        var lru_seq: u64 = std.math.maxInt(u64);
        for (self.entries, 0..) |slot, i| {
            const entry = slot orelse return i;
            if (entry.last_used < lru_seq) {
                lru_seq = entry.last_used;
                lru_idx = i;
            }
        }
        return lru_idx;
    }
};

fn fileExists(dir: std.Io.Dir, io: std.Io, name: []const u8) bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file;
}

fn loadSnapshotFromCacheAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    norm_root: []const u8,
    lower_sha: []const u8,
) !?nav_index.Snapshot {
    const dir_path = try cacheDirAlloc(allocator, cache_root, norm_root, lower_sha);
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer dir.close(io);

    const nav_bytes = dir.readFileAlloc(io, nav_file_name, allocator, .limited(nav_index.max_document_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.StreamTooLong => return error.DocumentTooLarge,
        else => return err,
    };
    if (nav_bytes) |bytes| {
        defer allocator.free(bytes);
        return try nav_index.Snapshot.parseJsonAlloc(allocator, bytes);
    }

    const scip_bytes = dir.readFileAlloc(io, scip_file_name, allocator, .limited(scip_proto.max_input_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.StreamTooLong => return error.DocumentTooLarge,
        else => return err,
    };
    defer allocator.free(scip_bytes);
    return try scip_compile.compileScipAlloc(allocator, scip_bytes);
}

pub fn writeSnapshotCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    repo_root: []const u8,
    sha: []const u8,
    snapshot: *const nav_index.Snapshot,
) !void {
    const dir_path = try cacheDirAlloc(allocator, cache_root, repo_root, sha);
    defer allocator.free(dir_path);

    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{ .permissions = .fromMode(0o700) });
    defer dir.close(io);

    const json_bytes = try snapshot.writeJsonAlloc(allocator);
    defer allocator.free(json_bytes);

    var output = try dir.createFileAtomic(io, nav_file_name, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer output.deinit(io);
    try output.file.writeStreamingAll(io, json_bytes);
    try output.file.sync(io);
    try output.replace(io);
}

pub fn cacheRootAlloc(allocator: std.mem.Allocator) ![]u8 {
    const xdg = if (std.c.getenv("XDG_CACHE_HOME")) |raw| std.mem.span(raw) else null;
    if (xdg) |value| {
        if (value.len > 0 and std.fs.path.isAbsolute(value) and std.mem.indexOfScalar(u8, value, 0) == null) {
            return cacheRootFromValuesAlloc(allocator, value, null);
        }
    }
    const home = try home_path.getHome(allocator);
    defer allocator.free(home);
    return cacheRootFromValuesAlloc(allocator, null, home);
}

pub fn cacheRootFromValuesAlloc(
    allocator: std.mem.Allocator,
    xdg_cache_home: ?[]const u8,
    home: ?[]const u8,
) ![]u8 {
    if (xdg_cache_home) |value| {
        if (value.len > 0 and std.fs.path.isAbsolute(value) and std.mem.indexOfScalar(u8, value, 0) == null) {
            const trimmed = trimTrailingSlashes(value);
            if (std.mem.eql(u8, trimmed, "/")) {
                return allocator.dupe(u8, "/matcha/scip");
            }
            return std.fmt.allocPrint(allocator, "{s}/matcha/scip", .{trimmed});
        }
    }
    const base_home = home orelse return error.MissingHome;
    if (base_home.len == 0 or std.mem.indexOfScalar(u8, base_home, 0) != null) return error.MissingHome;
    const trimmed = trimTrailingSlashes(base_home);
    if (std.mem.eql(u8, trimmed, "/")) {
        return allocator.dupe(u8, "/.cache/matcha/scip");
    }
    return std.fmt.allocPrint(allocator, "{s}/.cache/matcha/scip", .{trimmed});
}

pub fn repoCacheDirAlloc(
    allocator: std.mem.Allocator,
    cache_root: []const u8,
    repo_root: []const u8,
) ![]u8 {
    const norm_cache = try normalizeAbsolutePath(cache_root, error.InvalidCacheRoot);
    const norm_repo = try normalizeAbsolutePath(repo_root, error.InvalidRepoRoot);
    const hash = std.hash.Wyhash.hash(0, norm_repo);
    if (std.mem.eql(u8, norm_cache, "/")) {
        return std.fmt.allocPrint(allocator, "/{x:0>16}", .{hash});
    }
    return std.fmt.allocPrint(allocator, "{s}/{x:0>16}", .{ norm_cache, hash });
}

pub fn cacheDirAlloc(
    allocator: std.mem.Allocator,
    cache_root: []const u8,
    repo_root: []const u8,
    sha: []const u8,
) ![]u8 {
    if (!validSha(sha)) return error.InvalidSha;
    var sha_buf: [64]u8 = undefined;
    const lower_sha = lowercaseSha(&sha_buf, sha);
    const repo_dir = try repoCacheDirAlloc(allocator, cache_root, repo_root);
    defer allocator.free(repo_dir);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ repo_dir, lower_sha });
}

pub fn validSha(sha: []const u8) bool {
    if (sha.len != 40 and sha.len != 64) return false;
    for (sha) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub fn validateRelativePath(rel_path: []const u8) error{InvalidPath}!void {
    if (rel_path.len == 0) return error.InvalidPath;
    if (rel_path[0] == '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, rel_path, '\\') != null) return error.InvalidPath;
    if (!std.unicode.utf8ValidateSlice(rel_path)) return error.InvalidPath;

    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |segment| {
        if (segment.len == 0) return error.InvalidPath;
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidPath;
    }
}

pub fn readGitBlob(
    allocator: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    sha: []const u8,
    rel_path: []const u8,
) ReadBlobError!Source {
    const norm_root = try normalizeAbsolutePath(repo_root, error.InvalidRepoRoot);
    if (!validSha(sha)) return error.InvalidSha;
    try validateRelativePath(rel_path);

    var sha_buf: [64]u8 = undefined;
    const lower_sha = lowercaseSha(&sha_buf, sha);

    const object = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ lower_sha, rel_path });
    defer allocator.free(object);

    var child = std.process.spawn(io, .{
        .argv = &.{ "git", "--no-optional-locks", "show", object },
        .cwd = .{ .path = norm_root },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitCommandFailed,
    };
    defer child.kill(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    const timeout = (std.Io.Timeout{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } }).toDeadline(io);

    var truncated = false;
    while (multi_reader.fill(64, timeout)) |_| {
        if (stderr_reader.buffered().len > 64 * 1024) return error.GitCommandFailed;
        if (stdout_reader.buffered().len > max_source_file_bytes) {
            truncated = true;
            break;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return error.GitCommandFailed,
    }

    multi_reader.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitCommandFailed,
    };

    if (!truncated) {
        const term = child.wait(io) catch return error.GitCommandFailed;
        if (!term.success()) return error.SourceNotFound;
    }

    const raw_stdout = try multi_reader.toOwnedSlice(0);
    defer allocator.free(raw_stdout);

    var text = raw_stdout[0..@min(raw_stdout.len, max_source_file_bytes)];
    if (truncated) {
        std.debug.assert(text.len == max_source_file_bytes);
        var tail = text.len - 1;
        while (tail > text.len - 4 and (text[tail] & 0xc0) == 0x80) tail -= 1;
        const seq_len = std.unicode.utf8ByteSequenceLength(text[tail]) catch return error.BinaryFile;
        if (tail + seq_len > text.len) text = text[0..tail];
    }

    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) {
        return error.BinaryFile;
    }

    const owned_path = try allocator.dupe(u8, rel_path);
    errdefer allocator.free(owned_path);
    const owned_content = try allocator.dupe(u8, text);

    return .{
        .path = owned_path,
        .language = languageForPath(rel_path),
        .content = owned_content,
        .lineCount = lineCount(owned_content),
        .truncated = truncated,
    };
}

pub fn languageForPath(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    const extensions = .{
        .{ ".java", "java" }, .{ ".rb", "ruby" },       .{ ".zig", "zig" },        .{ ".ts", "typescript" },
        .{ ".tsx", "tsx" },   .{ ".js", "javascript" }, .{ ".jsx", "jsx" },        .{ ".svelte", "svelte" },
        .{ ".json", "json" }, .{ ".md", "markdown" },   .{ ".html", "html" },      .{ ".css", "css" },
        .{ ".xml", "xml" },   .{ ".py", "python" },     .{ ".sh", "shellscript" }, .{ ".yml", "yaml" },
        .{ ".yaml", "yaml" }, .{ ".go", "go" },         .{ ".rs", "rust" },        .{ ".sql", "sql" },
        .{ ".kt", "kotlin" }, .{ ".c", "c" },           .{ ".cpp", "cpp" },
    };
    inline for (extensions) |entry| if (std.ascii.eqlIgnoreCase(extension, entry[0])) return entry[1];
    return "text";
}

pub fn lineCount(text: []const u8) usize {
    return if (text.len == 0) 0 else std.mem.count(u8, text, "\n") + @as(usize, @intFromBool(text[text.len - 1] != '\n'));
}

fn normalizeAbsolutePath(path: []const u8, err: anytype) ![]const u8 {
    if (path.len == 0 or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) {
        return err;
    }
    return trimTrailingSlashes(path);
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var trimmed = path;
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    return trimmed;
}

fn lowercaseSha(buf: *[64]u8, sha: []const u8) []const u8 {
    std.debug.assert(sha.len == 40 or sha.len == 64);
    for (sha, 0..) |byte, i| {
        buf[i] = std.ascii.toLower(byte);
    }
    return buf[0..sha.len];
}
