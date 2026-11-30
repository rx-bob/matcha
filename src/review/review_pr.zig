const std = @import("std");

pub const PrRef = struct {
    host: []const u8,
    owner: []const u8,
    repo: []const u8,
    number: u32,
};

fn slug(value: []const u8) bool {
    if (value.len == 0 or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    }
    return true;
}

pub fn parsePrUrl(input: []const u8) ?PrRef {
    const prefix = "https://github.com/";
    if (!std.mem.startsWith(u8, input, prefix)) return null;
    const parts = input[prefix.len..];
    var segments = std.mem.splitScalar(u8, parts[0 .. std.mem.indexOfAny(u8, parts, "?#") orelse parts.len], '/');
    const owner = segments.next() orelse return null;
    const repo = segments.next() orelse return null;
    if (!slug(owner) or !slug(repo)) return null;
    if (!std.mem.eql(u8, segments.next() orelse return null, "pull")) return null;
    const digits = segments.next() orelse return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const number = std.fmt.parseUnsigned(u32, digits, 10) catch return null;
    if (number == 0) return null;
    if (segments.next()) |suffix| {
        if (suffix.len == 0) {
            if (segments.next() != null) return null;
        } else {
            if (!std.mem.eql(u8, suffix, "files") and !std.mem.eql(u8, suffix, "commits")) return null;
            if (segments.next()) |tail| if (tail.len != 0 or segments.next() != null) return null;
        }
    }
    return .{ .host = "github.com", .owner = owner, .repo = repo, .number = number };
}

pub const PrMetadata = struct {
    number: u32,
    title: []const u8,
    url: []const u8,
    baseRefName: []const u8,
    baseRefOid: []const u8,
    headRefName: []const u8,
    headRefOid: []const u8,
    commits: []const struct { oid: []const u8, messageHeadline: []const u8 },
};

pub fn validSha(sha: []const u8) bool {
    if (sha.len != 40 and sha.len != 64) return false;
    for (sha) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn matchesRemote(remote: []const u8, pr: PrRef) bool {
    const prefixes = [_][]const u8{ "https://github.com/", "git@github.com:", "ssh://git@github.com/", "git://github.com/" };
    for (prefixes) |prefix| {
        if (!std.ascii.startsWithIgnoreCase(remote, prefix)) continue;
        const full = remote[prefix.len..];
        const name = if (std.mem.endsWith(u8, full, ".git")) full[0 .. full.len - 4] else full;
        const separator = std.mem.indexOfScalar(u8, name, '/') orelse return false;
        return std.ascii.eqlIgnoreCase(name[0..separator], pr.owner) and
            std.ascii.eqlIgnoreCase(name[separator + 1 ..], pr.repo);
    }
    return false;
}

pub fn verifyRemote(allocator: std.mem.Allocator, io: std.Io, git_program: []const u8, repo_root: []const u8, pr: PrRef) !void {
    const remote = try command(allocator, io, repo_root, &.{ git_program, "remote", "get-url", "origin" });
    defer allocator.free(remote);
    if (!matchesRemote(std.mem.trimEnd(u8, remote, "\r\n"), pr)) return error.PrRemoteMismatch;
}

pub fn resolvePrMetadata(allocator: std.mem.Allocator, io: std.Io, gh_program: []const u8, pr_url: []const u8, repo_root: []const u8) !std.json.Parsed(PrMetadata) {
    const pr = parsePrUrl(pr_url) orelse return error.InvalidPrUrl;
    const canonical = try std.fmt.allocPrint(allocator, "https://github.com/{s}/{s}/pull/{d}", .{ pr.owner, pr.repo, pr.number });
    defer allocator.free(canonical);
    const bytes = command(allocator, io, repo_root, &.{
        gh_program,                                                               "pr", "view", canonical, "--json",
        "number,title,url,baseRefName,baseRefOid,headRefName,headRefOid,commits",
    }) catch |err| switch (err) {
        error.FileNotFound => return error.GitHubCliNotFound,
        error.CommandFailed => return error.GitHubPrViewFailed,
        else => return err,
    };
    defer allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(PrMetadata, allocator, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    errdefer parsed.deinit();
    const result = parsed.value;
    const actual = parsePrUrl(result.url) orelse return error.InvalidPrMetadata;
    if (result.number != pr.number or actual.number != pr.number or
        !std.ascii.eqlIgnoreCase(actual.owner, pr.owner) or !std.ascii.eqlIgnoreCase(actual.repo, pr.repo) or
        result.title.len == 0 or result.baseRefName.len == 0 or result.headRefName.len == 0 or
        !validSha(result.baseRefOid) or !validSha(result.headRefOid) or result.commits.len > 10_000)
        return error.InvalidPrMetadata;
    for (result.commits) |commit| if (!validSha(commit.oid)) return error.InvalidPrMetadata;
    return parsed;
}

pub fn ensurePrCommitsPresent(allocator: std.mem.Allocator, io: std.Io, git_program: []const u8, repo_root: []const u8, metadata: PrMetadata) !void {
    const head_ref = try std.fmt.allocPrint(allocator, "refs/pull/{d}/head", .{metadata.number});
    defer allocator.free(head_ref);
    const base_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{metadata.baseRefName});
    defer allocator.free(base_ref);
    const checked_ref = try command(allocator, io, repo_root, &.{ git_program, "check-ref-format", base_ref });
    defer allocator.free(checked_ref);
    for ([_][]const u8{ metadata.headRefOid, metadata.baseRefOid }, [_][]const u8{ head_ref, base_ref }) |sha, ref| {
        if (!validSha(sha)) return error.InvalidPrMetadata;
        const object = try std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{sha});
        defer allocator.free(object);
        const check = &.{ git_program, "cat-file", "-e", object };
        const existing = command(allocator, io, repo_root, check) catch |err| switch (err) {
            error.CommandFailed => null,
            else => return err,
        };
        if (existing) |bytes| {
            defer allocator.free(bytes);
            continue;
        }
        const fetched = try command(allocator, io, repo_root, &.{ git_program, "fetch", "--no-tags", "--no-recurse-submodules", "--refmap=", "--", "origin", ref });
        defer allocator.free(fetched);
        const verified = try command(allocator, io, repo_root, check);
        defer allocator.free(verified);
    }
}

pub fn command(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, argv: []const []const u8) ![]u8 {
    const run = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(120) } },
    });
    defer allocator.free(run.stderr);
    errdefer allocator.free(run.stdout);
    if (run.term != .exited or run.term.exited != 0) return error.CommandFailed;
    return run.stdout;
}
