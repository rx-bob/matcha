const std = @import("std");
const git_history = @import("../../../src/review/signals/git_history.zig");
const review_git = @import("../../../src/review/review_git.zig");
const signals_config = @import("../../../src/review/signals/config.zig");

const default_base_sha = "1111111111111111111111111111111111111111";

const FakeGit = struct {
    shallow: []const u8 = "false\n",
    shallow_fails: bool = false,
    log: []const u8 = "",
    log_fails: bool = false,
    calls: u32 = 0,
    arguments: [12][]const u8 = undefined,
    argument_count: usize = 0,
};

fn runnerFor(fake: *FakeGit) review_git.GitRunner {
    return .{ .context = @ptrCast(fake), .runFn = fakeRun };
}

fn fakeRun(
    context: ?*anyopaque,
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    limit: usize,
) anyerror![]u8 {
    _ = io;
    std.debug.assert(limit > 0);
    std.debug.assert(cwd.len > 0);
    std.debug.assert(argv.len >= 2);
    const fake: *FakeGit = @ptrCast(@alignCast(context.?));
    fake.calls +|= 1;
    if (std.mem.eql(u8, argv[1], "rev-parse")) {
        if (fake.shallow_fails) return error.GitFailed;
        return allocator.dupe(u8, fake.shallow);
    }
    std.debug.assert(std.mem.eql(u8, argv[1], "log"));
    fake.argument_count = @min(argv.len, fake.arguments.len);
    @memcpy(fake.arguments[0..fake.argument_count], argv[0..fake.argument_count]);
    if (fake.log_fails) return error.GitFailed;
    return allocator.dupe(u8, fake.log);
}

fn buildLog(allocator: std.mem.Allocator, commits: []const []const []const u8) ![]u8 {
    std.debug.assert(commits.len > 0);
    var log: std.ArrayList(u8) = .empty;
    errdefer log.deinit(allocator);
    for (commits) |paths| {
        try log.append(allocator, git_history.record_separator);
        try log.append(allocator, '\n');
        try log.append(allocator, '\n');
        for (paths) |path| {
            std.debug.assert(path.len > 0);
            try log.appendSlice(allocator, path);
            try log.append(allocator, '\n');
        }
    }
    return log.toOwnedSlice(allocator);
}

fn buildDuplicateCommitLog(
    allocator: std.mem.Allocator,
    changed_path: []const u8,
    peer_count: usize,
) ![]u8 {
    std.debug.assert(changed_path.len > 0);
    var log: std.ArrayList(u8) = .empty;
    errdefer log.deinit(allocator);
    try log.append(allocator, git_history.record_separator);
    try log.appendSlice(allocator, "\n\n");
    try log.appendSlice(allocator, changed_path);
    try log.append(allocator, '\n');
    try log.appendSlice(allocator, changed_path);
    try log.append(allocator, '\n');
    for (0..peer_count) |index| {
        const peer = try std.fmt.allocPrint(allocator, "src/peer_{d}.zig", .{index});
        defer allocator.free(peer);
        try log.appendSlice(allocator, peer);
        try log.append(allocator, '\n');
    }
    return log.toOwnedSlice(allocator);
}

fn analyzeFake(
    allocator: std.mem.Allocator,
    fake: *FakeGit,
    changed_paths: []const []const u8,
    config: signals_config.ReviewConfig,
) !git_history.Result {
    return git_history.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-git-history",
        .base_sha = default_base_sha,
        .changed_paths = changed_paths,
        .config = config,
        .git_runner = runnerFor(fake),
    });
}

fn findArgument(fake: *const FakeGit, expected: []const u8) bool {
    for (fake.arguments[0..fake.argument_count]) |argument| {
        if (std.mem.eql(u8, argument, expected)) return true;
    }
    return false;
}

test "synthetic log stream yields exact churn and co-change percentages" {
    const allocator = std.testing.allocator;
    const log = try buildLog(allocator, &.{
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/b.zig" },
        &.{ "src/a.zig", "src/x.zig", "docs/readme.md" },
    });
    defer allocator.free(log);
    var fake: FakeGit = .{ .log = log };
    const changed_paths = [_][]const u8{ "src/a.zig", "src/b.zig" };
    var config: signals_config.ReviewConfig = .{};
    config.thresholds.hotspot_touches = 5;
    config.thresholds.co_change_min_commits = 1;
    config.thresholds.co_change_min_confidence_pct = 20;

    var result = try analyzeFake(allocator, &fake, &changed_paths, config);
    defer result.deinit(allocator);

    try std.testing.expect(result.history_available);
    try std.testing.expect(!result.truncated);
    try std.testing.expectEqual(@as(u32, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 2), result.churn.len);
    try std.testing.expectEqualStrings("src/a.zig", result.churn[0].path);
    try std.testing.expectEqual(@as(u32, 5), result.churn[0].touches);
    try std.testing.expect(result.churn[0].isHotspot);
    try std.testing.expectEqualStrings("src/b.zig", result.churn[1].path);
    try std.testing.expectEqual(@as(u32, 1), result.churn[1].touches);
    try std.testing.expect(!result.churn[1].isHotspot);

    try std.testing.expectEqual(@as(usize, 2), result.missing_co_changes.len);
    const best = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/a.zig", best.changedPath);
    try std.testing.expectEqualStrings("src/x.zig", best.expectedPath);
    try std.testing.expectEqual(@as(u8, 80), best.confidencePct);
    try std.testing.expectEqual(@as(u32, 4), best.coChangeCount);
    try std.testing.expectEqual(@as(u32, 5), best.totalTouches);
    const weakest = result.missing_co_changes[1];
    try std.testing.expectEqualStrings("docs/readme.md", weakest.expectedPath);
    try std.testing.expectEqual(@as(u8, 20), weakest.confidencePct);
    try std.testing.expectEqual(@as(u32, 1), weakest.coChangeCount);
}

test "mega commits above the file cap never create co-change pairs" {
    const allocator = std.testing.allocator;
    var wide: [64][]const u8 = undefined;
    for (&wide, 0..) |*path, index| {
        path.* = try std.fmt.allocPrint(allocator, "wide/file_{d}.zig", .{index});
    }
    defer for (wide) |path| allocator.free(path);
    var narrow_log: std.ArrayList(u8) = .empty;
    defer narrow_log.deinit(allocator);
    for (0..3) |_| {
        try narrow_log.append(allocator, git_history.record_separator);
        try narrow_log.appendSlice(allocator, "\n\nsrc/a.zig\nsrc/small.zig\n");
    }
    var mega_log: std.ArrayList(u8) = .empty;
    defer mega_log.deinit(allocator);
    try mega_log.append(allocator, git_history.record_separator);
    try mega_log.appendSlice(allocator, "\n\nsrc/a.zig\n");
    for (wide) |path| {
        try mega_log.appendSlice(allocator, path);
        try mega_log.append(allocator, '\n');
    }
    const log = try std.mem.concat(allocator, u8, &.{ narrow_log.items, mega_log.items });
    defer allocator.free(log);
    var fake: FakeGit = .{ .log = log };
    const changed_paths = [_][]const u8{"src/a.zig"};
    var config: signals_config.ReviewConfig = .{};
    config.thresholds.co_change_min_commits = 2;

    var result = try analyzeFake(allocator, &fake, &changed_paths, config);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 4), result.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 1), result.missing_co_changes.len);
    const entry = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/small.zig", entry.expectedPath);
    try std.testing.expectEqual(@as(u32, 3), entry.coChangeCount);
    try std.testing.expectEqual(@as(u8, 75), entry.confidencePct);
}

test "shallow clone detection degrades without git log" {
    const allocator = std.testing.allocator;
    var fake: FakeGit = .{ .shallow = "true\n" };
    const changed_paths = [_][]const u8{"src/a.zig"};

    var result = try analyzeFake(allocator, &fake, &changed_paths, .{});
    defer result.deinit(allocator);

    try std.testing.expect(!result.history_available);
    try std.testing.expectEqual(@as(usize, 0), result.churn.len);
    try std.testing.expectEqual(@as(usize, 0), result.missing_co_changes.len);
    try std.testing.expectEqual(@as(u32, 1), fake.calls);
}

test "shallow probe failure and missing base revision stay non fatal" {
    const allocator = std.testing.allocator;
    const changed_paths = [_][]const u8{"src/a.zig"};
    var failing_probe: FakeGit = .{ .shallow_fails = true };
    var probe_result = try analyzeFake(allocator, &failing_probe, &changed_paths, .{});
    defer probe_result.deinit(allocator);
    try std.testing.expect(!probe_result.history_available);
    try std.testing.expectEqual(@as(usize, 0), probe_result.churn.len);

    var failing_log: FakeGit = .{ .log_fails = true };
    var log_result = try analyzeFake(allocator, &failing_log, &changed_paths, .{});
    defer log_result.deinit(allocator);
    try std.testing.expect(!log_result.history_available);
    try std.testing.expectEqual(@as(usize, 0), log_result.missing_co_changes.len);
    try std.testing.expectEqual(@as(u32, 2), failing_log.calls);
}

test "empty history and empty diff produce no bogus signals" {
    const allocator = std.testing.allocator;
    var fake: FakeGit = .{ .log = "" };
    const changed_paths = [_][]const u8{"src/a.zig"};

    var result = try analyzeFake(allocator, &fake, &changed_paths, .{});
    defer result.deinit(allocator);

    try std.testing.expect(result.history_available);
    try std.testing.expectEqual(@as(u32, 2), fake.calls);
    try std.testing.expectEqual(@as(u32, 0), result.churn[0].touches);
    try std.testing.expect(!result.churn[0].isHotspot);
    try std.testing.expectEqual(@as(usize, 0), result.missing_co_changes.len);

    var unused: FakeGit = .{};
    var empty = try analyzeFake(allocator, &unused, &.{}, .{});
    defer empty.deinit(allocator);
    try std.testing.expect(!empty.history_available);
    try std.testing.expectEqual(@as(u32, 0), unused.calls);
}

test "quoted paths and renamed paths resolve to the new path" {
    const allocator = std.testing.allocator;
    const quoted = "\"src/caf\\303\\251.zig\"";
    const braced = "src/{legacy => fresh}/helper.zig";
    const plain = "legacy/a.zig => fresh/a.zig";
    const log = try buildLog(allocator, &.{
        &.{quoted},
        &.{ quoted, braced },
        &.{ quoted, plain },
        &.{ quoted, braced },
    });
    defer allocator.free(log);
    var fake: FakeGit = .{ .log = log };
    const changed_paths = [_][]const u8{"src/café.zig"};
    var config: signals_config.ReviewConfig = .{};
    config.thresholds.co_change_min_commits = 1;
    config.thresholds.co_change_min_confidence_pct = 20;

    var result = try analyzeFake(allocator, &fake, &changed_paths, config);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 4), result.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 2), result.missing_co_changes.len);
    const heaviest = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/fresh/helper.zig", heaviest.expectedPath);
    try std.testing.expectEqual(@as(u32, 2), heaviest.coChangeCount);
    try std.testing.expectEqual(@as(u8, 50), heaviest.confidencePct);
    const lightest = result.missing_co_changes[1];
    try std.testing.expectEqualStrings("fresh/a.zig", lightest.expectedPath);
    try std.testing.expectEqual(@as(u32, 1), lightest.coChangeCount);
    try std.testing.expectEqual(@as(u8, 25), lightest.confidencePct);
}

test "history queries use one log invocation with configured bounds" {
    const allocator = std.testing.allocator;
    const log = try buildLog(allocator, &.{&.{"src/a.zig"}});
    defer allocator.free(log);
    var fake: FakeGit = .{ .log = log };
    var changed: [120][]const u8 = undefined;
    for (&changed, 0..) |*path, index| {
        path.* = try std.fmt.allocPrint(allocator, "src/file_{d}.zig", .{index});
    }
    defer for (changed) |path| allocator.free(path);
    var config: signals_config.ReviewConfig = .{};
    config.history.days = 30;
    config.history.max_commits = 5;

    var result = try analyzeFake(allocator, &fake, &changed, config);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 9), fake.argument_count);
    try std.testing.expectEqualStrings("git", fake.arguments[0]);
    try std.testing.expectEqualStrings("log", fake.arguments[1]);
    try std.testing.expect(findArgument(&fake, "--no-merges"));
    try std.testing.expect(findArgument(&fake, "--name-only"));
    try std.testing.expect(findArgument(&fake, "--format=%x1e"));
    try std.testing.expect(findArgument(&fake, "-n"));
    try std.testing.expect(findArgument(&fake, "5"));
    try std.testing.expect(findArgument(&fake, "--since=30.days.ago"));
    try std.testing.expectEqualStrings(default_base_sha, fake.arguments[8]);
    try std.testing.expectEqual(@as(usize, 120), result.churn.len);
}

test "threshold overrides change hotspot and confidence outcomes" {
    const allocator = std.testing.allocator;
    const log = try buildLog(allocator, &.{
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/x.zig" },
    });
    defer allocator.free(log);
    var fake: FakeGit = .{ .log = log };
    const changed_paths = [_][]const u8{"src/a.zig"};

    var strict: signals_config.ReviewConfig = .{};
    strict.thresholds.co_change_min_confidence_pct = 100;
    strict.thresholds.hotspot_touches = 3;
    var strict_result = try analyzeFake(allocator, &fake, &changed_paths, strict);
    defer strict_result.deinit(allocator);
    try std.testing.expect(strict_result.churn[0].isHotspot);
    try std.testing.expectEqual(@as(usize, 1), strict_result.missing_co_changes.len);
    try std.testing.expectEqual(@as(u8, 100), strict_result.missing_co_changes[0].confidencePct);

    var relaxed: signals_config.ReviewConfig = .{};
    relaxed.thresholds.co_change_min_confidence_pct = 60;
    relaxed.thresholds.co_change_min_commits = 4;
    relaxed.thresholds.hotspot_touches = 4;
    var relaxed_result = try analyzeFake(allocator, &fake, &changed_paths, relaxed);
    defer relaxed_result.deinit(allocator);
    try std.testing.expect(!relaxed_result.churn[0].isHotspot);
    try std.testing.expectEqual(@as(usize, 0), relaxed_result.missing_co_changes.len);
}

test "byte cap truncation keeps complete commit blocks only" {
    const allocator = std.testing.allocator;
    const pattern = "\x1e\nsrc/a.zig\nsrc/b.zig\n";
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(allocator);
    try log.ensureTotalCapacity(allocator, git_history.max_log_bytes);
    var commits: u32 = 0;
    while (log.items.len + pattern.len <= git_history.max_log_bytes) {
        try log.appendSlice(allocator, pattern);
        commits += 1;
    }
    std.debug.assert(commits > 1);
    try log.appendSlice(allocator, "\x1esrc/broken");
    try log.appendNTimes(allocator, 'x', git_history.max_log_bytes - log.items.len);
    std.debug.assert(log.items.len == git_history.max_log_bytes);

    var fake: FakeGit = .{ .log = log.items };
    const changed_paths = [_][]const u8{"src/a.zig"};
    var result = try analyzeFake(allocator, &fake, &changed_paths, .{});
    defer result.deinit(allocator);

    try std.testing.expect(result.history_available);
    try std.testing.expect(result.truncated);
    try std.testing.expectEqual(commits, result.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 1), result.missing_co_changes.len);
    const entry = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/b.zig", entry.expectedPath);
    try std.testing.expectEqual(commits, entry.coChangeCount);
    try std.testing.expectEqual(@as(u8, 100), entry.confidencePct);
}

test "truncation drops the final incomplete commit record" {
    const allocator = std.testing.allocator;
    const pattern = "\x1e\nsrc/a.zig\nsrc/b.zig\n";
    const tail = "\x1esrc/a.zig\nsrc/partial";
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(allocator);
    try log.ensureTotalCapacity(allocator, git_history.max_log_bytes);
    var commits: u32 = 0;
    while (log.items.len + pattern.len + tail.len <= git_history.max_log_bytes) {
        try log.appendSlice(allocator, pattern);
        commits += 1;
    }
    std.debug.assert(commits > 1);
    try log.appendSlice(allocator, tail);
    try log.appendNTimes(allocator, 'x', git_history.max_log_bytes - log.items.len);
    std.debug.assert(log.items.len == git_history.max_log_bytes);

    var fake: FakeGit = .{ .log = log.items };
    const changed_paths = [_][]const u8{"src/a.zig"};
    var result = try analyzeFake(allocator, &fake, &changed_paths, .{});
    defer result.deinit(allocator);

    try std.testing.expect(result.history_available);
    try std.testing.expect(result.truncated);
    try std.testing.expectEqual(commits, result.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 1), result.missing_co_changes.len);
    const entry = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/a.zig", entry.changedPath);
    try std.testing.expectEqualStrings("src/b.zig", entry.expectedPath);
    try std.testing.expectEqual(commits, entry.coChangeCount);
    try std.testing.expectEqual(commits, entry.totalTouches);
    try std.testing.expectEqual(@as(u8, 100), entry.confidencePct);
}

test "crlf records trim the carriage return and keep trailing spaces" {
    const allocator = std.testing.allocator;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(allocator);
    for (0..3) |_| {
        try log.appendSlice(allocator, "\x1e\r\n\r\nsrc/a.zig\r\nsrc/x.zig\r\n");
    }
    try log.appendSlice(allocator, "\x1e\r\n\r\nsrc/trailing \r\n");
    var fake: FakeGit = .{ .log = log.items };
    const changed_paths = [_][]const u8{ "src/a.zig", "src/trailing " };
    var config: signals_config.ReviewConfig = .{};
    config.thresholds.co_change_min_commits = 1;
    config.thresholds.co_change_min_confidence_pct = 1;

    var result = try analyzeFake(allocator, &fake, &changed_paths, config);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 3), result.churn[0].touches);
    try std.testing.expectEqual(@as(u32, 1), result.churn[1].touches);
    try std.testing.expectEqual(@as(usize, 1), result.missing_co_changes.len);
    const entry = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/a.zig", entry.changedPath);
    try std.testing.expectEqualStrings("src/x.zig", entry.expectedPath);
    try std.testing.expectEqual(@as(u32, 3), entry.coChangeCount);
    try std.testing.expectEqual(@as(u8, 100), entry.confidencePct);
}

test "mega commit gate counts unique paths in a commit" {
    const allocator = std.testing.allocator;
    const changed_path = "src/a.zig";
    var config: signals_config.ReviewConfig = .{};
    config.thresholds.co_change_min_commits = 1;
    config.thresholds.co_change_min_confidence_pct = 1;

    const eligible_log = try buildDuplicateCommitLog(allocator, changed_path, 49);
    defer allocator.free(eligible_log);
    var eligible_fake: FakeGit = .{ .log = eligible_log };
    var eligible = try analyzeFake(allocator, &eligible_fake, &.{changed_path}, config);
    defer eligible.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), eligible.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 3), eligible.missing_co_changes.len);
    for (eligible.missing_co_changes) |entry| {
        try std.testing.expectEqual(@as(u32, 1), entry.coChangeCount);
        try std.testing.expectEqual(@as(u8, 100), entry.confidencePct);
    }

    const excluded_log = try buildDuplicateCommitLog(allocator, changed_path, 50);
    defer allocator.free(excluded_log);
    var excluded_fake: FakeGit = .{ .log = excluded_log };
    var excluded = try analyzeFake(allocator, &excluded_fake, &.{changed_path}, config);
    defer excluded.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), excluded.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 0), excluded.missing_co_changes.len);
}

fn runGit(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    argv: []const []const u8,
) ![]u8 {
    const output = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(output.stderr);
    errdefer allocator.free(output.stdout);
    try std.testing.expect(output.term.success());
    return output.stdout;
}

fn initRepository(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const commands = [_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "config", "user.email", "test@example.com" },
        &.{ "git", "config", "user.name", "Matcha Test" },
        &.{ "git", "config", "commit.gpgsign", "false" },
    };
    for (commands) |argv| {
        const output = try runGit(allocator, io, root, argv);
        allocator.free(output);
    }
}

fn commitEverything(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    message: []const u8,
) ![]u8 {
    const add = try runGit(allocator, io, root, &.{ "git", "add", "-A" });
    allocator.free(add);
    const commit = try runGit(allocator, io, root, &.{ "git", "commit", "-q", "-m", message });
    allocator.free(commit);
    const head = try runGit(allocator, io, root, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(head);
    return allocator.dupe(u8, std.mem.trim(u8, head, " \t\r\n"));
}

test "temp repository integration reads real git log history" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDirPath(io, "src");
    try initRepository(allocator, io, root);

    var base_sha: []u8 = undefined;
    for (0..4) |round| {
        const a = try std.fmt.allocPrint(allocator, "a{d}\n", .{round});
        defer allocator.free(a);
        const b = try std.fmt.allocPrint(allocator, "b{d}\n", .{round});
        defer allocator.free(b);
        try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = a });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = b });
        const message = try std.fmt.allocPrint(allocator, "round {d}", .{round});
        defer allocator.free(message);
        const head = try commitEverything(allocator, io, root, message);
        if (round == 3) base_sha = head else allocator.free(head);
    }
    defer allocator.free(base_sha);

    const changed_paths = [_][]const u8{"src/a.zig"};
    var result = try git_history.analyze(allocator, io, .{
        .repo_root = root,
        .base_sha = base_sha,
        .changed_paths = &changed_paths,
    });
    defer result.deinit(allocator);

    try std.testing.expect(result.history_available);
    try std.testing.expectEqual(@as(usize, 1), result.churn.len);
    try std.testing.expectEqual(@as(u32, 4), result.churn[0].touches);
    try std.testing.expectEqual(@as(usize, 1), result.missing_co_changes.len);
    const entry = result.missing_co_changes[0];
    try std.testing.expectEqualStrings("src/a.zig", entry.changedPath);
    try std.testing.expectEqualStrings("src/b.zig", entry.expectedPath);
    try std.testing.expectEqual(@as(u32, 4), entry.coChangeCount);
    try std.testing.expectEqual(@as(u32, 4), entry.totalTouches);
    try std.testing.expectEqual(@as(u8, 100), entry.confidencePct);
}

fn allocationProbe(allocator: std.mem.Allocator) !void {
    const log = try buildLog(allocator, &.{
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/x.zig" },
        &.{ "src/a.zig", "src/quote\"and\\slash.zig" },
        &.{ "src/{old => new}/renamed.zig", "src/a.zig" },
    });
    defer allocator.free(log);
    var fake: FakeGit = .{ .log = log };
    const changed_paths = [_][]const u8{"src/a.zig"};
    var config: signals_config.ReviewConfig = .{};
    config.thresholds.co_change_min_commits = 1;
    config.thresholds.co_change_min_confidence_pct = 10;
    var result = try analyzeFake(allocator, &fake, &changed_paths, config);
    defer result.deinit(allocator);
    try std.testing.expect(result.history_available);
    try std.testing.expect(result.missing_co_changes.len > 0);
}

test "git history analysis frees every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        allocationProbe,
        .{},
    );
}
