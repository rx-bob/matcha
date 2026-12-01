const std = @import("std");
const home_path = @import("../path.zig");
const pr = @import("review_pr.zig");

pub const max_cached_worktrees = 5;
const manifest_limit = 1024 * 1024;
const manifest_name = "manifest.json";

pub const Entry = struct {
    path: []const u8,
    repo_root: []const u8,
    pr_number: u32,
    head_sha: []const u8,
    last_used_epoch: i64,
};

pub const Checkout = struct {
    path: []const u8,
    lease: std.Io.File,

    pub fn deinit(self: Checkout, allocator: std.mem.Allocator, io: std.Io) void {
        self.lease.close(io);
        allocator.free(self.path);
    }
};

pub fn defaultCacheRootAlloc(allocator: std.mem.Allocator) ![]const u8 {
    return home_path.expandHomePath(allocator, "~/.cache/matcha");
}

pub fn cachePathAlloc(allocator: std.mem.Allocator, cache_root: []const u8, repo_root: []const u8, number: u32, sha: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(cache_root) or !std.fs.path.isAbsolute(repo_root) or
        std.mem.indexOfScalar(u8, cache_root, 0) != null or std.mem.indexOfScalar(u8, repo_root, 0) != null or
        number == 0 or !pr.validSha(sha)) return error.InvalidCacheEntry;
    const hash = std.hash.Wyhash.hash(0, repo_root);
    return std.fmt.allocPrint(allocator, "{s}/worktrees/{x:0>16}/pr-{d}-{s}", .{ cache_root, hash, number, sha[0..12] });
}

pub fn cachePathForShaAlloc(allocator: std.mem.Allocator, cache_root: []const u8, repo_root: []const u8, sha: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(cache_root) or !std.fs.path.isAbsolute(repo_root) or
        std.mem.indexOfScalar(u8, cache_root, 0) != null or std.mem.indexOfScalar(u8, repo_root, 0) != null or
        !pr.validSha(sha)) return error.InvalidCacheEntry;
    const hash = std.hash.Wyhash.hash(0, repo_root);
    return std.fmt.allocPrint(allocator, "{s}/worktrees/{x:0>16}/sha-{s}", .{ cache_root, hash, sha[0..12] });
}

fn openCache(allocator: std.mem.Allocator, io: std.Io, cache_root: []const u8) !std.Io.Dir {
    const path = try std.fs.path.join(allocator, &.{ cache_root, "worktrees" });
    defer allocator.free(path);
    return std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = .fromMode(0o700) });
}

fn lockCache(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    return dir.createFile(io, "manifest.lock", .{ .truncate = false, .lock = .exclusive, .permissions = .fromMode(0o600) });
}

fn leaseName(buffer: []u8, entry: Entry) ![]u8 {
    return std.fmt.bufPrint(buffer, "lease-{x}-{d}-{s}", .{ std.hash.Wyhash.hash(0, entry.repo_root), entry.pr_number, entry.head_sha });
}

fn leaseWorktree(io: std.Io, dir: std.Io.Dir, entry: Entry, lock: std.Io.File.Lock, nonblocking: bool) !std.Io.File {
    var buffer: [128]u8 = undefined;
    const lease_name = try leaseName(&buffer, entry);
    return dir.createFile(io, lease_name, .{
        .truncate = false,
        .lock = lock,
        .lock_nonblocking = nonblocking,
        .permissions = .fromMode(0o600),
    });
}

pub fn loadManifest(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, cache_root: []const u8) !std.json.Parsed([]const Entry) {
    const bytes = dir.readFileAlloc(io, manifest_name, allocator, .limited(manifest_limit)) catch |err| switch (err) {
        error.FileNotFound => return std.json.parseFromSlice([]const Entry, allocator, "[]", .{}),
        else => return err,
    };
    defer allocator.free(bytes);
    const parsed = try std.json.parseFromSlice([]const Entry, allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value.len > max_cached_worktrees) return error.InvalidCacheEntry;
    for (parsed.value, 0..) |entry, index| {
        const expected = if (entry.pr_number == 0)
            try cachePathForShaAlloc(allocator, cache_root, entry.repo_root, entry.head_sha)
        else
            try cachePathAlloc(allocator, cache_root, entry.repo_root, entry.pr_number, entry.head_sha);
        defer allocator.free(expected);
        if (!std.mem.eql(u8, expected, entry.path)) return error.InvalidCacheEntry;
        for (parsed.value[0..index]) |other| {
            if (std.mem.eql(u8, other.path, entry.path)) return error.InvalidCacheEntry;
        }
    }
    return parsed;
}

pub fn saveManifest(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, entries: []const Entry) !void {
    std.debug.assert(entries.len <= max_cached_worktrees);
    const bytes = try std.json.Stringify.valueAlloc(allocator, entries, .{});
    defer allocator.free(bytes);
    var output = try dir.createFileAtomic(io, manifest_name, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer output.deinit(io);
    try output.file.writeStreamingAll(io, bytes);
    try output.file.sync(io);
    try output.replace(io);
}

fn currentHeadMatches(allocator: std.mem.Allocator, io: std.Io, git: []const u8, entry: Entry) bool {
    const head = pr.command(allocator, io, entry.path, &.{ git, "rev-parse", "--verify", "HEAD" }) catch return false;
    defer allocator.free(head);
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, head, "\r\n"), entry.head_sha)) return false;
    const root = pr.command(allocator, io, entry.path, &.{ git, "rev-parse", "--show-toplevel" }) catch return false;
    defer allocator.free(root);
    return std.mem.eql(u8, std.mem.trimEnd(u8, root, "\r\n"), entry.path);
}

fn removeLease(io: std.Io, dir: std.Io.Dir, entry: Entry) void {
    var buffer: [128]u8 = undefined;
    const name = leaseName(&buffer, entry) catch unreachable;
    dir.deleteFile(io, name) catch {};
}

fn directoryExists(io: std.Io, path: []const u8) bool {
    std.debug.assert(path.len > 0);
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false }) catch return false;
    dir.close(io);
    return true;
}

fn runGitIgnoringMissingCwd(
    allocator: std.mem.Allocator,
    io: std.Io,
    git: []const u8,
    cwd: []const u8,
    args: []const []const u8,
) !void {
    std.debug.assert(git.len > 0);
    std.debug.assert(cwd.len > 0);
    std.debug.assert(args.len > 0);
    const stdout = pr.command(allocator, io, cwd, args) catch |err| switch (err) {
        error.FileNotFound => {
            if (directoryExists(io, cwd)) return err;
            return;
        },
        else => return err,
    };
    allocator.free(stdout);
}

fn remove(allocator: std.mem.Allocator, io: std.Io, git: []const u8, entry: Entry) !void {
    std.debug.assert(entry.path.len > 0);
    std.debug.assert(entry.repo_root.len > 0);
    const repo_present = directoryExists(io, entry.repo_root);
    const worktree_present = directoryExists(io, entry.path);
    if (repo_present) {
        if (worktree_present) {
            try runGitIgnoringMissingCwd(
                allocator,
                io,
                git,
                entry.repo_root,
                &.{ git, "worktree", "remove", "--force", "--", entry.path },
            );
        }
        try runGitIgnoringMissingCwd(
            allocator,
            io,
            git,
            entry.repo_root,
            &.{ git, "worktree", "prune" },
        );
    }
    if (!worktree_present) return;
    try std.Io.Dir.deleteTree(.cwd(), io, entry.path);
}

pub fn acquire(allocator: std.mem.Allocator, io: std.Io, git: []const u8, cache_root: []const u8, repo_root: []const u8, number: u32, sha: []const u8) !Checkout {
    const path = try cachePathAlloc(allocator, cache_root, repo_root, number, sha);
    errdefer allocator.free(path);
    return acquireAtPath(allocator, io, git, cache_root, repo_root, number, sha, path);
}

pub fn acquireForSha(allocator: std.mem.Allocator, io: std.Io, git: []const u8, cache_root: []const u8, repo_root: []const u8, sha: []const u8) !Checkout {
    const path = try cachePathForShaAlloc(allocator, cache_root, repo_root, sha);
    errdefer allocator.free(path);
    return acquireAtPath(allocator, io, git, cache_root, repo_root, 0, sha, path);
}

fn acquireAtPath(allocator: std.mem.Allocator, io: std.Io, git: []const u8, cache_root: []const u8, repo_root: []const u8, number: u32, sha: []const u8, path: []u8) !Checkout {
    const dir = try openCache(allocator, io, cache_root);
    defer dir.close(io);
    const lock = try lockCache(io, dir);
    defer lock.close(io);
    const manifest = try loadManifest(allocator, io, dir, cache_root);
    defer manifest.deinit();
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.appendSlice(allocator, manifest.value);
    var now: i64 = @intCast(std.Io.Clock.real.now(io).toNanoseconds());
    for (entries.items) |existing| now = @max(now, existing.last_used_epoch +| 1);
    const entry: Entry = .{ .path = path, .repo_root = repo_root, .pr_number = number, .head_sha = sha, .last_used_epoch = now };
    for (entries.items, 0..) |existing, index| {
        if (!std.mem.eql(u8, existing.path, path)) continue;
        if (!std.mem.eql(u8, existing.head_sha, sha)) return error.WorktreePathCollision;
        if (currentHeadMatches(allocator, io, git, existing)) {
            const lease = try leaseWorktree(io, dir, entry, .shared, false);
            errdefer lease.close(io);
            entries.items[index].last_used_epoch = now;
            try saveManifest(allocator, io, dir, entries.items);
            return .{ .path = path, .lease = lease };
        }
        const stale = try leaseWorktree(io, dir, existing, .exclusive, true);
        defer stale.close(io);
        try remove(allocator, io, git, existing);
        removeLease(io, dir, existing);
        _ = entries.orderedRemove(index);
        try saveManifest(allocator, io, dir, entries.items);
        break;
    }

    if (entries.items.len == max_cached_worktrees) {
        std.mem.sort(Entry, entries.items, {}, struct {
            fn older(_: void, a: Entry, b: Entry) bool {
                return a.last_used_epoch < b.last_used_epoch;
            }
        }.older);
        var evicted = false;
        for (entries.items, 0..) |candidate, index| {
            const lease = leaseWorktree(io, dir, candidate, .exclusive, true) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            defer lease.close(io);
            try remove(allocator, io, git, candidate);
            removeLease(io, dir, candidate);
            _ = entries.orderedRemove(index);
            try saveManifest(allocator, io, dir, entries.items);
            evicted = true;
            break;
        }
        if (!evicted) return error.WorktreeCacheBusy;
    }

    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const lease = try leaseWorktree(io, dir, entry, .shared, false);
    errdefer {
        lease.close(io);
        removeLease(io, dir, entry);
    }
    const existing_checkout = currentHeadMatches(allocator, io, git, entry);
    if (!existing_checkout) {
        const stdout = try pr.command(allocator, io, repo_root, &.{ git, "-c", "core.hooksPath=/dev/null", "worktree", "add", "--detach", "--", path, sha });
        defer allocator.free(stdout);
    }
    errdefer if (!existing_checkout) remove(allocator, io, git, entry) catch {};
    try entries.append(allocator, entry);
    try saveManifest(allocator, io, dir, entries.items);
    return .{ .path = path, .lease = lease };
}

pub fn cleanWorktrees(allocator: std.mem.Allocator, io: std.Io, git: []const u8, cache_root: []const u8, repo_root: ?[]const u8) !usize {
    const path = try std.fs.path.join(allocator, &.{ cache_root, "worktrees" });
    defer allocator.free(path);
    const dir = std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    const lock = try lockCache(io, dir);
    defer lock.close(io);
    const manifest = try loadManifest(allocator, io, dir, cache_root);
    defer manifest.deinit();
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.appendSlice(allocator, manifest.value);
    var removed: usize = 0;
    var index = entries.items.len;
    while (index > 0) {
        index -= 1;
        const entry = entries.items[index];
        if (repo_root) |root| if (!std.mem.eql(u8, root, entry.repo_root)) continue;
        const lease = leaseWorktree(io, dir, entry, .exclusive, true) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        defer lease.close(io);
        try remove(allocator, io, git, entry);
        removeLease(io, dir, entry);
        _ = entries.orderedRemove(index);
        try saveManifest(allocator, io, dir, entries.items);
        removed += 1;
    }
    return removed;
}
