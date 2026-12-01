const std = @import("std");
const worktree = @import("../../src/review/review_worktree.zig");

test "review cache manifest round trips bounded worktree entries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = "/cache/matcha";
    const repo = "/workspace/repository";
    const sha = "0123456789abcdef0123456789abcdef01234567";
    const path = try worktree.cachePathAlloc(allocator, root, repo, 23, sha);
    defer allocator.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, "/pr-23-0123456789ab"));
    try worktree.saveManifest(allocator, io, tmp.dir, &.{.{
        .path = path,
        .repo_root = repo,
        .pr_number = 23,
        .head_sha = sha,
        .last_used_epoch = 42,
    }});
    const manifest = try worktree.loadManifest(allocator, io, tmp.dir, root);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 1), manifest.value.len);
    try std.testing.expectEqualStrings(path, manifest.value[0].path);
    try std.testing.expectEqual(@as(i64, 42), manifest.value[0].last_used_epoch);
    try std.testing.expectError(error.InvalidCacheEntry, worktree.loadManifest(allocator, io, tmp.dir, "/wrong"));
}

test "worktree acquisition reuses the checkout and evicts the least recently used idle entry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = cwd_buffer[0..try tmp.dir.realPath(io, &cwd_buffer)];
    const cache = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache);
    const mock = try std.fs.path.join(allocator, &.{ root, "fake-git" });
    defer allocator.free(mock);
    const script =
        \\#!/bin/sh
        \\set -eu
        \\if [ "$1" = "-c" ]; then shift 2; fi
        \\case "$1 $2" in
        \\  "worktree add") mkdir "$5"; printf '%s\n' "$6" > "$5/head";;
        \\  "worktree remove") rm "$5/head"; rmdir "$5";;
        \\  "worktree prune") ;;
        \\  "rev-parse --verify") cat head;;
        \\  "rev-parse --show-toplevel") pwd -P;;
        \\  *) exit 2;;
        \\esac
    ;
    {
        const file = try tmp.dir.createFile(io, "fake-git", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, script);
    }
    const sha = "0123456789abcdef0123456789abcdef01234567";
    for (1..6) |index| {
        const checkout = try worktree.acquire(allocator, io, mock, cache, root, @intCast(index), sha);
        defer checkout.deinit(allocator, io);
    }
    {
        const reused = try worktree.acquire(allocator, io, mock, cache, root, 1, sha);
        defer reused.deinit(allocator, io);
        const next = try worktree.acquire(allocator, io, mock, cache, root, 6, sha);
        defer next.deinit(allocator, io);
        const evicted = try worktree.cachePathAlloc(allocator, cache, root, 2, sha);
        defer allocator.free(evicted);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, evicted, .{}));
        try std.Io.Dir.accessAbsolute(io, reused.path, .{});
        try std.testing.expectEqual(@as(usize, 3), try worktree.cleanWorktrees(allocator, io, mock, cache, root));
        try std.Io.Dir.accessAbsolute(io, next.path, .{});
    }
    try std.testing.expectEqual(@as(usize, 2), try worktree.cleanWorktrees(allocator, io, mock, cache, null));
    try std.testing.expectEqual(@as(usize, 0), try worktree.cleanWorktrees(allocator, io, mock, cache, null));
}

test "worktree eviction tolerates a deleted repo root and still removes the cache directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = cwd_buffer[0..try tmp.dir.realPath(io, &cwd_buffer)];
    const cache = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache);
    const mock = try std.fs.path.join(allocator, &.{ root, "fake-git" });
    defer allocator.free(mock);
    const repo_gone = try std.fs.path.join(allocator, &.{ root, "repo-gone" });
    defer allocator.free(repo_gone);
    const repo_live = try std.fs.path.join(allocator, &.{ root, "repo-live" });
    defer allocator.free(repo_live);
    try tmp.dir.createDirPath(io, "repo-gone");
    try tmp.dir.createDirPath(io, "repo-live");
    const script =
        \\#!/bin/sh
        \\set -eu
        \\if [ "$1" = "-c" ]; then shift 2; fi
        \\case "$1 $2" in
        \\  "worktree add") mkdir "$5"; printf '%s\n' "$6" > "$5/head";;
        \\  "worktree remove") rm "$5/head"; rmdir "$5";;
        \\  "worktree prune") ;;
        \\  "rev-parse --verify") cat head;;
        \\  "rev-parse --show-toplevel") pwd -P;;
        \\  *) exit 2;;
        \\esac
    ;
    {
        const file = try tmp.dir.createFile(io, "fake-git", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, script);
    }

    const sha = "0123456789abcdef0123456789abcdef01234567";
    for (1..6) |index| {
        const checkout = try worktree.acquire(allocator, io, mock, cache, repo_gone, @intCast(index), sha);
        checkout.deinit(allocator, io);
        const cached = try worktree.cachePathAlloc(allocator, cache, repo_gone, @intCast(index), sha);
        defer allocator.free(cached);
        try std.Io.Dir.accessAbsolute(io, cached, .{});
    }
    const evicted = try worktree.cachePathAlloc(allocator, cache, repo_gone, 1, sha);
    defer allocator.free(evicted);

    std.Io.Dir.deleteTree(.cwd(), io, repo_gone) catch |err| return err;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, repo_gone, .{}));

    const fresh = try worktree.acquire(allocator, io, mock, cache, repo_live, 9, sha);
    defer fresh.deinit(allocator, io);
    try std.Io.Dir.accessAbsolute(io, fresh.path, .{});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, evicted, .{}));

    var worktree_dir = try openWorktreeDir(io, allocator, cache);
    defer worktree_dir.close(io);
    const manifest = try worktree.loadManifest(allocator, io, worktree_dir, cache);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 5), manifest.value.len);
    for (manifest.value) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.path, evicted));
    }
}

fn openWorktreeDir(io: std.Io, allocator: std.mem.Allocator, cache: []const u8) !std.Io.Dir {
    const worktree_dir = try std.fs.path.join(allocator, &.{ cache, "worktrees" });
    defer allocator.free(worktree_dir);
    return std.Io.Dir.openDirAbsolute(io, worktree_dir, .{ .follow_symlinks = false });
}

test "acquireForSha creates and reuses commit worktree and cleanWorktrees removes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = cwd_buffer[0..try tmp.dir.realPath(io, &cwd_buffer)];
    const cache = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache);
    const mock = try std.fs.path.join(allocator, &.{ root, "fake-git" });
    defer allocator.free(mock);
    const script =
        \\#!/bin/sh
        \\set -eu
        \\if [ "$1" = "-c" ]; then shift 2; fi
        \\case "$1 $2" in
        \\  "worktree add") mkdir "$5"; printf '%s\n' "$6" > "$5/head";;
        \\  "worktree remove") rm "$5/head"; rmdir "$5";;
        \\  "worktree prune") ;;
        \\  "rev-parse --verify") cat head;;
        \\  "rev-parse --show-toplevel") pwd -P;;
        \\  *) exit 2;;
        \\esac
    ;
    {
        const file = try tmp.dir.createFile(io, "fake-git", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, script);
    }

    const base_sha = "1111111111111111111111111111111111111111";
    const expected = try worktree.cachePathForShaAlloc(allocator, cache, root, base_sha);
    defer allocator.free(expected);
    try std.testing.expect(std.mem.endsWith(u8, expected, "/sha-111111111111"));

    {
        const first = try worktree.acquireForSha(allocator, io, mock, cache, root, base_sha);
        defer first.deinit(allocator, io);
        try std.testing.expectEqualStrings(expected, first.path);
        try std.Io.Dir.accessAbsolute(io, first.path, .{});
    }
    {
        const second = try worktree.acquireForSha(allocator, io, mock, cache, root, base_sha);
        defer second.deinit(allocator, io);
        try std.testing.expectEqualStrings(expected, second.path);
    }

    const worktree_dir = try std.fs.path.join(allocator, &.{ cache, "worktrees" });
    defer allocator.free(worktree_dir);
    const dir = try std.Io.Dir.openDirAbsolute(io, worktree_dir, .{ .follow_symlinks = false });
    defer dir.close(io);
    const manifest = try worktree.loadManifest(allocator, io, dir, cache);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 1), manifest.value.len);
    try std.testing.expectEqual(@as(u32, 0), manifest.value[0].pr_number);

    try std.testing.expectEqual(@as(usize, 1), try worktree.cleanWorktrees(allocator, io, mock, cache, root));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, expected, .{}));
}
