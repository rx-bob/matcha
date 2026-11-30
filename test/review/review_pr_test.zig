const std = @import("std");
const pr = @import("../../src/review/review_pr.zig");

test "GitHub PR references accept display suffixes and reject other targets" {
    const cases = [_][]const u8{
        "https://github.com/owner/project/pull/17",
        "https://github.com/owner/project/pull/17/",
        "https://github.com/owner/project/pull/17/files?diff=split#file",
        "https://github.com/owner/project/pull/17/commits",
    };
    for (cases) |url| {
        const result = pr.parsePrUrl(url).?;
        try std.testing.expectEqualStrings("owner", result.owner);
        try std.testing.expectEqualStrings("project", result.repo);
        try std.testing.expectEqual(@as(u32, 17), result.number);
    }
    for ([_][]const u8{
        "deadbeef",                                "main",                                      "https://github.example.com/owner/project/pull/17",
        "https://github.com/owner/project/pull/0", "https://github.com/owner/project/pull/+17", "https://github.com/owner/project/pull/17/files/invalid",
        "https://github.com/../project/pull/17",
    }) |url| try std.testing.expect(pr.parsePrUrl(url) == null);
}

test "GitHub CLI metadata is owned and validates canonical PR identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const mock = try std.fs.path.join(allocator, &.{ cwd, "fake-gh" });
    defer allocator.free(mock);
    const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const good =
        "#!/bin/sh\ncat <<'JSON'\n" ++
        "{\"number\":17,\"title\":\"Vérifier les paiements\",\"url\":\"https://github.com/owner/project/pull/17\",\"baseRefName\":\"main\",\"baseRefOid\":\"" ++ sha ++
        "\",\"headRefName\":\"change\",\"headRefOid\":\"" ++ sha ++
        "\",\"commits\":[{\"oid\":\"" ++ sha ++ "\",\"messageHeadline\":\"Validate order\"},{\"oid\":\"" ++ sha ++ "\",\"messageHeadline\":\"Add tests\"}]}\nJSON\n";
    {
        const file = try tmp.dir.createFile(io, "fake-gh", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, good);
    }
    const url = "https://github.com/owner/project/pull/17/files";
    const metadata = try pr.resolvePrMetadata(allocator, io, mock, url, cwd);
    defer metadata.deinit();
    try std.testing.expectEqualStrings("Vérifier les paiements", metadata.value.title);
    try std.testing.expectEqual(@as(usize, 2), metadata.value.commits.len);
    try std.testing.expectError(error.GitHubPrViewFailed, pr.resolvePrMetadata(allocator, io, "/usr/bin/false", url, cwd));
}

test "GitHub PR commit resolution fetches only missing objects without updating refs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const mock = try std.fs.path.join(allocator, &.{ cwd, "fake-git" });
    defer allocator.free(mock);
    const base = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const head = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const script =
        \\#!/bin/sh
        \\set -eu
        \\case "$1" in
        \\  check-ref-format) [ "$2" = refs/heads/main ];;
        \\  cat-file)
        \\    case "$3" in
        \\      a*) exit 0;;
        \\      b*) test -f head-fetched;;
        \\      *) exit 2;;
        \\    esac;;
        \\  fetch)
        \\    [ "$*" = "fetch --no-tags --no-recurse-submodules --refmap= -- origin refs/pull/17/head" ]
        \\    touch head-fetched;;
        \\  remote) printf '%s\n' 'git@github.com:owner/project.git';;
        \\  *) exit 2;;
        \\esac
    ;
    {
        const file = try tmp.dir.createFile(io, "fake-git", .{ .permissions = .fromMode(0o700) });
        defer file.close(io);
        try file.writeStreamingAll(io, script);
    }
    const remote = pr.parsePrUrl("https://github.com/owner/project/pull/17").?;
    try pr.verifyRemote(allocator, io, mock, cwd, remote);
    const wrong = pr.parsePrUrl("https://github.com/owner/different/pull/17").?;
    try std.testing.expectError(error.PrRemoteMismatch, pr.verifyRemote(allocator, io, mock, cwd, wrong));
    const metadata: pr.PrMetadata = .{
        .number = 17,
        .title = "Review payments",
        .url = "https://github.com/owner/project/pull/17",
        .baseRefName = "main",
        .baseRefOid = base,
        .headRefName = "review",
        .headRefOid = head,
        .commits = &.{},
    };
    try pr.ensurePrCommitsPresent(allocator, io, mock, cwd, metadata);
    try tmp.dir.access(io, "head-fetched", .{});
}
