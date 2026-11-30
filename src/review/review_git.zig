const std = @import("std");

pub const FileStatus = enum { added, modified, deleted, renamed, copied, type_changed, unmerged, unknown };

pub const CommitSummary = struct { sha: []const u8, subject: []const u8 };
pub const DiffFileSummary = struct {
    oldPath: []const u8,
    newPath: []const u8,
    status: FileStatus,
    additions: u64,
    deletions: u64,
};
pub const DiffDocument = struct { rawPatch: []const u8, files: []DiffFileSummary };
pub const ReviewRange = struct {
    arena: *std.heap.ArenaAllocator,
    repoRoot: []const u8,
    project: []const u8,
    baseRef: []const u8,
    baseSha: []const u8,
    headRef: []const u8,
    headSha: []const u8,
    commits: []CommitSummary,
    diff: DiffDocument,

    pub fn deinit(self: *ReviewRange, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const max_patch_bytes: usize = 8 * 1024 * 1024;
pub const max_metadata_bytes: usize = 4 * 1024 * 1024;

pub const GitError = error{
    NotRepository,
    InvalidRevision,
    EmptyDiff,
    PatchTooLarge,
    GitFailed,
    InvalidDiffOutput,
} || std.mem.Allocator.Error;

pub const GitRunner = struct {
    context: ?*anyopaque = null,
    runFn: *const fn (?*anyopaque, std.mem.Allocator, std.Io, []const []const u8, []const u8, usize) anyerror![]u8 = runGit,

    pub fn run(self: GitRunner, allocator: std.mem.Allocator, io: std.Io, git: []const u8, cwd: []const u8, args: []const []const u8, limit: usize) ![]u8 {
        std.debug.assert(git.len > 0);
        std.debug.assert(cwd.len > 0);
        std.debug.assert(args.len > 0);
        const argv = try allocator.alloc([]const u8, args.len + 1);
        defer allocator.free(argv);
        argv[0] = git;
        @memcpy(argv[1..], args);
        return self.runFn(self.context, allocator, io, argv, cwd, limit);
    }
};

pub fn collectCommitRange(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_program: []const u8,
    start_ref: []const u8,
) GitError!ReviewRange {
    return collectCommitRangeWithRunner(allocator, io, git_program, start_ref, .{});
}

pub fn collectCommitRangeWithRunner(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_program: []const u8,
    start_ref: []const u8,
    runner: GitRunner,
) GitError!ReviewRange {
    return collectCommitRangeAt(allocator, io, git_program, ".", start_ref, runner);
}

pub fn collectCommitRangeAt(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_program: []const u8,
    cwd: []const u8,
    start_ref: []const u8,
    runner: GitRunner,
) GitError!ReviewRange {
    std.debug.assert(cwd.len > 0);
    if (start_ref.len == 0 or std.mem.indexOfScalar(u8, start_ref, 0) != null) return error.InvalidRevision;
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const a = arena.allocator();
    const root_bytes = try runChecked(runner, a, io, git_program, cwd, &.{ "rev-parse", "--show-toplevel" }, 64 * 1024, error.NotRepository);
    const root = trimLine(root_bytes);
    if (root.len == 0) return error.NotRepository;
    const base_args = [_][]const u8{ "rev-parse", "--verify", "--end-of-options", "COMMIT^{commit}" };
    const verify_args = try a.dupe([]const u8, &base_args);
    verify_args[3] = try std.fmt.allocPrint(a, "{s}^{{commit}}", .{start_ref});
    const base_out = try runChecked(runner, a, io, git_program, root, verify_args, 128 * 1024, error.InvalidRevision);
    const base_sha = trimLine(base_out);
    if (base_sha.len == 0) return error.InvalidRevision;
    const head_out = try runChecked(runner, a, io, git_program, root, &.{ "rev-parse", "--verify", "HEAD^{commit}" }, 128 * 1024, error.NotRepository);
    const head_sha = trimLine(head_out);
    if (head_sha.len == 0) return error.NotRepository;
    const log_range = try std.fmt.allocPrint(a, "{s}..{s}", .{ base_sha, head_sha });
    const log_bytes = try runChecked(runner, a, io, git_program, root, &.{ "log", "--format=%H%x1f%s", log_range }, max_metadata_bytes, error.GitFailed);
    const commits = try parseCommits(a, log_bytes);
    const name_status = try runChecked(runner, a, io, git_program, root, &.{ "diff", "--name-status", "-z", "--no-ext-diff", "--no-textconv", "-M", base_sha, head_sha }, max_metadata_bytes, error.GitFailed);
    const numstat = try runChecked(runner, a, io, git_program, root, &.{ "diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", "-M", base_sha, head_sha }, max_metadata_bytes, error.GitFailed);
    const files = try parseDiffSummary(a, name_status, numstat);
    if (files.len == 0) return error.EmptyDiff;
    const patch_result = runner.run(a, io, git_program, root, &.{ "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=3", "-M", base_sha, head_sha }, max_patch_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.PatchTooLarge,
        else => return error.GitFailed,
    };
    if (patch_result.len > max_patch_bytes) return error.PatchTooLarge;
    if (patch_result.len == 0) return error.EmptyDiff;
    const project = std.fs.path.basename(root);
    return .{
        .arena = arena,
        .repoRoot = try a.dupe(u8, root),
        .project = try a.dupe(u8, project),
        .baseRef = try a.dupe(u8, start_ref),
        .baseSha = try a.dupe(u8, base_sha),
        .headRef = "HEAD",
        .headSha = try a.dupe(u8, head_sha),
        .commits = commits,
        .diff = .{ .rawPatch = patch_result, .files = files },
    };
}

pub fn parseDiffSummary(allocator: std.mem.Allocator, name_status: []const u8, numstat: []const u8) ![]DiffFileSummary {
    const names = try parseNames(allocator, name_status);
    defer allocator.free(names);
    const stats = try parseStats(allocator, numstat);
    defer allocator.free(stats);
    if (names.len != stats.len) return error.InvalidDiffOutput;
    const result = try allocator.alloc(DiffFileSummary, names.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |file| {
            allocator.free(file.oldPath);
            allocator.free(file.newPath);
        }
        allocator.free(result);
    }
    for (names, stats, 0..) |name, stat, index| {
        if (name.status == .renamed or name.status == .copied) {
            if (!std.mem.eql(u8, name.oldPath, stat.oldPath) or !std.mem.eql(u8, name.newPath, stat.newPath)) return error.InvalidDiffOutput;
        } else {
            const expected_path = if (name.oldPath.len > 0) name.oldPath else name.newPath;
            if (!std.mem.eql(u8, expected_path, stat.oldPath) or !std.mem.eql(u8, expected_path, stat.newPath)) return error.InvalidDiffOutput;
        }
        result[index] = .{
            .oldPath = try allocator.dupe(u8, name.oldPath),
            .newPath = allocator.dupe(u8, name.newPath) catch |err| {
                allocator.free(result[index].oldPath);
                return err;
            },
            .status = name.status,
            .additions = stat.additions,
            .deletions = stat.deletions,
        };
        initialized += 1;
    }
    return result;
}

const Name = struct { oldPath: []const u8, newPath: []const u8, status: FileStatus };
const Stat = struct { oldPath: []const u8, newPath: []const u8, additions: u64, deletions: u64 };

fn parseNames(allocator: std.mem.Allocator, bytes: []const u8) ![]Name {
    var fields = std.mem.splitScalar(u8, bytes, 0);
    var result: std.ArrayList(Name) = .empty;
    errdefer result.deinit(allocator);
    while (fields.next()) |status_field| {
        if (status_field.len == 0) continue;
        const code = status_field[0];
        const status: FileStatus = switch (code) {
            'A' => .added,
            'M' => .modified,
            'D' => .deleted,
            'R' => .renamed,
            'C' => .copied,
            'T' => .type_changed,
            'U' => .unmerged,
            else => .unknown,
        };
        if (status == .unknown or status_field.len == 0) return error.InvalidDiffOutput;
        const first = fields.next() orelse return error.InvalidDiffOutput;
        const old_path: []const u8 = if (status == .added) "" else first;
        const new_path = if (status == .deleted) "" else if (status == .renamed or status == .copied)
            fields.next() orelse return error.InvalidDiffOutput
        else
            first;
        try result.append(allocator, .{ .oldPath = old_path, .newPath = new_path, .status = status });
    }
    return result.toOwnedSlice(allocator);
}

fn parseStats(allocator: std.mem.Allocator, bytes: []const u8) ![]Stat {
    var fields = std.mem.splitScalar(u8, bytes, 0);
    var result: std.ArrayList(Stat) = .empty;
    errdefer result.deinit(allocator);
    while (fields.next()) |field| {
        if (field.len == 0) continue;
        var columns = std.mem.splitScalar(u8, field, '\t');
        const additions_text = columns.next() orelse return error.InvalidDiffOutput;
        const deletions_text = columns.next() orelse return error.InvalidDiffOutput;
        const name = columns.next() orelse return error.InvalidDiffOutput;
        if (columns.next() != null) return error.InvalidDiffOutput;
        const additions = parseCount(additions_text) orelse return error.InvalidDiffOutput;
        const deletions = parseCount(deletions_text) orelse return error.InvalidDiffOutput;
        const old_path, const new_path = if (name.len == 0) blk: {
            const old = fields.next() orelse return error.InvalidDiffOutput;
            const new = fields.next() orelse return error.InvalidDiffOutput;
            break :blk .{ old, new };
        } else .{ name, name };
        try result.append(allocator, .{ .oldPath = old_path, .newPath = new_path, .additions = additions, .deletions = deletions });
    }
    return result.toOwnedSlice(allocator);
}

fn parseCount(bytes: []const u8) ?u64 {
    if (bytes.len == 1 and bytes[0] == '-') return 0;
    return std.fmt.parseInt(u64, bytes, 10) catch null;
}

fn parseCommits(allocator: std.mem.Allocator, bytes: []const u8) ![]CommitSummary {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var commits: std.ArrayList(CommitSummary) = .empty;
    errdefer commits.deinit(allocator);
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const separator = std.mem.indexOfScalar(u8, line, 0x1f) orelse return error.InvalidDiffOutput;
        const sha = line[0..separator];
        const subject = line[separator + 1 ..];
        if (sha.len == 0) return error.InvalidDiffOutput;
        try commits.append(allocator, .{ .sha = try allocator.dupe(u8, sha), .subject = try allocator.dupe(u8, subject) });
    }
    return commits.toOwnedSlice(allocator);
}

fn runChecked(
    runner: GitRunner,
    allocator: std.mem.Allocator,
    io: std.Io,
    git: []const u8,
    cwd: []const u8,
    args: []const []const u8,
    limit: usize,
    failure: GitError,
) GitError![]u8 {
    const output = runner.run(allocator, io, git, cwd, args, limit) catch return failure;
    return output;
}

fn runGit(_: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8, limit: usize) anyerror![]u8 {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        allocator.free(result.stdout);
        return error.GitFailed;
    }
    return result.stdout;
}

fn trimLine(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t\r\n");
}
