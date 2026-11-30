const std = @import("std");
const subject = @import("../../src/review/review_git.zig");

test "diff summary handles add modify delete rename and binary files" {
    const names = "A\x00New.java\x00M\x00Same.java\x00D\x00Gone.java\x00R100\x00Before.java\x00After.java\x00M\x00Icon.png\x00";
    const stats = "3\t0\tNew.java\x002\t1\tSame.java\x000\t4\tGone.java\x001\t1\t\x00Before.java\x00After.java\x00-\t-\tIcon.png\x00";
    const files = try subject.parseDiffSummary(std.testing.allocator, names, stats);
    defer {
        for (files) |file| {
            std.testing.allocator.free(file.oldPath);
            std.testing.allocator.free(file.newPath);
        }
        std.testing.allocator.free(files);
    }
    try std.testing.expectEqual(@as(usize, 5), files.len);
    try std.testing.expectEqual(subject.FileStatus.added, files[0].status);
    try std.testing.expectEqualStrings("New.java", files[0].newPath);
    try std.testing.expectEqual(@as(u64, 3), files[0].additions);
    try std.testing.expectEqual(subject.FileStatus.renamed, files[3].status);
    try std.testing.expectEqualStrings("Before.java", files[3].oldPath);
    try std.testing.expectEqualStrings("After.java", files[3].newPath);
    try std.testing.expectEqual(@as(u64, 0), files[4].additions);
}

test "diff summary rejects mismatched and malformed output" {
    try std.testing.expectError(error.InvalidDiffOutput, subject.parseDiffSummary(std.testing.allocator, "M\x00a\x00", "1\t0\tb\x00"));
    try std.testing.expectError(error.InvalidDiffOutput, subject.parseDiffSummary(std.testing.allocator, "R100\x00a\x00", "1\t0\ta\x00"));
}

test "commit range collector resolves revision argv and reads metadata without git writes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const helper = try std.fs.path.join(allocator, &.{ root, "fake-git" });
    defer allocator.free(helper);
    const script =
        "#!/bin/sh\n" ++
        "set -eu\n" ++
        "if [ \"$1\" = rev-parse ] && [ \"$2\" = --show-toplevel ]; then pwd -P; exit 0; fi\n" ++
        "if [ \"$1\" = rev-parse ] && [ \"$2\" = --verify ] && [ \"$3\" = --end-of-options ]; then printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'; exit 0; fi\n" ++
        "if [ \"$1\" = rev-parse ] && [ \"$2\" = --verify ]; then printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\\n'; exit 0; fi\n" ++
        "if [ \"$1\" = log ]; then printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\\037Changed\\n'; exit 0; fi\n" ++
        "if [ \"$1\" = diff ] && [ \"$2\" = --name-status ]; then printf 'M\\000file.txt\\000'; exit 0; fi\n" ++
        "if [ \"$1\" = diff ] && [ \"$2\" = --numstat ]; then printf '2\\t1\\tfile.txt\\000'; exit 0; fi\n" ++
        "if [ \"$1\" = diff ]; then printf 'diff --git a/file.txt b/file.txt\\n'; exit 0; fi\n" ++
        "exit 2\n";
    {
        const file = try tmp.dir.createFile(io, "fake-git", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, script);
    }
    var range = try subject.collectCommitRangeAt(allocator, io, helper, root, "main", .{});
    defer range.deinit(allocator);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", range.baseSha);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", range.headSha);
    try std.testing.expectEqual(@as(usize, 1), range.commits.len);
    try std.testing.expectEqualStrings("Changed", range.commits[0].subject);
    try std.testing.expectEqualStrings("diff --git a/file.txt b/file.txt\n", range.diff.rawPatch);
    try std.testing.expectEqual(@as(u64, 2), range.diff.files[0].additions);
}
