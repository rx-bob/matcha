const std = @import("std");
const schema = @import("review_schema.zig");
const personas = @import("review_personas.zig");
const git = @import("review_git.zig");
const runner_mod = @import("review_runner.zig");
const options_mod = @import("review_options.zig");
const progress_mod = @import("review_progress.zig");
const loop_backend = @import("../loop/loop_backend.zig");
const loop_options = @import("../loop/loop_options.zig");
const loop_config = @import("../loop/loop_config.zig");
const review_pr = @import("review_pr.zig");
const worktree = @import("review_worktree.zig");
const render_html = @import("../render/render_html.zig");
const serve = @import("../serve/serve.zig");
const serve_routes = @import("../serve/serve_routes.zig");
const serve_options = @import("../serve/serve_options.zig");
const signals_config = @import("signals/config.zig");
const signals_schema = @import("signals/schema.zig");
const signals_pipeline = @import("signals/pipeline.zig");

pub const ExitCode = serve_options.ExitCode;
pub const git_program = "git";
pub const gh_program = "gh";

pub const ReviewServices = struct {
    git_program: []const u8 = "git",
    gh_program: []const u8 = "gh",
    cwd: ?[]const u8 = null,
    cache_root: ?[]const u8 = null,
    user_config_path: ?[]const u8 = null,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
) !ExitCode {
    return runWithServices(allocator, io, args, stdout, stderr, environment, runner_override, .{});
}

pub fn runWithServices(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
    services: ReviewServices,
) !ExitCode {
    const parsed = options_mod.parse(allocator, args);
    const command = switch (parsed) {
        .ok => |value| value,
        .err => |err| {
            try stderr.print("matcha review: {s}\n", .{@errorName(err)});
            try writeHelp(stderr);
            return .usage;
        },
    };
    defer options_mod.deinit(allocator, command);
    switch (command) {
        .help => {
            try writeHelp(stdout);
            return .ok;
        },
        .clean => |clean| return runClean(allocator, io, clean, stdout, stderr, services),
        .review => |review_options| return runReview(
            allocator,
            io,
            review_options,
            stdout,
            stderr,
            environment,
            runner_override,
            services,
        ),
    }
}

fn runReview(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: options_mod.ReviewOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    environment: *const std.process.Environ.Map,
    runner_override: ?loop_backend.BackendRunner,
    services: ReviewServices,
) !ExitCode {
    const scratch = try allocator.create(std.heap.ArenaAllocator);
    scratch.* = std.heap.ArenaAllocator.init(allocator);
    defer {
        scratch.deinit();
        allocator.destroy(scratch);
    }
    const a = scratch.allocator();
    var repo_range: ?git.ReviewRange = null;
    defer if (repo_range) |*value| value.deinit(a);
    var source: schema.ReviewSource = undefined;
    var checkout: ?worktree.Checkout = null;
    defer if (checkout) |value| value.deinit(a, io);
    var checkout_root: []const u8 = undefined;
    var pr_metadata: ?std.json.Parsed(review_pr.PrMetadata) = null;
    defer if (pr_metadata) |*value| value.deinit();
    const target_pr = review_pr.parsePrUrl(options.target);
    if (target_pr) |pr_ref| {
        const cwd = services.cwd orelse try std.process.currentPathAlloc(io, a);
        const root = try resolveRepoRoot(a, io, services.git_program, cwd);
        review_pr.verifyRemote(a, io, services.git_program, root, pr_ref) catch |err| {
            try stderr.print("matcha review: PR repository mismatch or git failure: {s}\n", .{@errorName(err)});
            return .failure;
        };
        pr_metadata = review_pr.resolvePrMetadata(a, io, services.gh_program, options.target, root) catch |err| {
            try stderr.print("matcha review: cannot resolve GitHub PR: {s}\n", .{@errorName(err)});
            return .failure;
        };
        review_pr.ensurePrCommitsPresent(a, io, services.git_program, root, pr_metadata.?.value) catch |err| {
            try stderr.print("matcha review: PR commits are unavailable locally: {s}\n", .{@errorName(err)});
            return .failure;
        };
        const cache_root = services.cache_root orelse try worktree.defaultCacheRootAlloc(a);
        checkout = try worktree.acquire(a, io, services.git_program, cache_root, root, pr_ref.number, pr_metadata.?.value.headRefOid);
        checkout_root = checkout.?.path;
        repo_range = try git.collectCommitRangeAt(a, io, services.git_program, checkout_root, pr_metadata.?.value.baseRefOid, .{});
        source = try sourceFromPr(a, root, checkout_root, pr_metadata.?.value);
    } else {
        repo_range = git.collectCommitRangeAt(a, io, services.git_program, services.cwd orelse ".", options.target, .{}) catch |err| {
            if (err == error.InvalidRevision) {
                try stderr.print("matcha review: base revision does not resolve to a local commit: {s}\n", .{options.target});
            } else {
                try stderr.print("matcha review: cannot collect commit range: {s}\n", .{@errorName(err)});
            }
            return .failure;
        };
        checkout_root = repo_range.?.repoRoot;
        source = try sourceFromRange(a, repo_range.?);
    }

    const loop_config_path = try signals_config.configPathAlloc(a, environment, "loop.json");
    const user_config_path = if (services.user_config_path) |explicit|
        explicit
    else blk: {
        const review_config_path = try signals_config.configPathAlloc(a, environment, "config.json");
        break :blk if (pathExists(io, review_config_path)) review_config_path else loop_config_path;
    };
    const project_config_path = try std.fs.path.join(a, &.{ source.repoRoot, ".matcha.json" });
    var resolved_review_config = signals_config.resolve(a, io, user_config_path, project_config_path, stderr) catch |err| {
        try stderr.print("matcha review: cannot resolve review config: {s}\n", .{@errorName(err)});
        return .failure;
    };
    defer resolved_review_config.deinit();
    const review_config = resolved_review_config.config;
    const cli_config: loop_options.RunOptions = .{
        .backend = .codex,
        .turn_timeout_seconds = if (options.timeout_explicit) options.timeout_seconds else null,
        .turn_timeout_explicit = options.timeout_explicit,
        .prompt = "",
    };
    var resolved_config = loop_config.resolve(a, io, cli_config, loop_config_path, project_config_path, stderr) catch |err| {
        try stderr.print("matcha review: cannot resolve loop defaults: {s}\n", .{@errorName(err)});
        return .failure;
    };
    defer resolved_config.deinit();

    const review_signals = try signals_pipeline.analyze(a, io, .{
        .repo_root = source.repoRoot,
        .checkout_root = source.checkoutRoot,
        .base_sha = source.baseSha,
        .head_sha = source.headSha,
        .diff = repo_range.?.diff,
        .config = review_config,
        .git_program = services.git_program,
        .ast = .{ .git_program = services.git_program },
    });

    var no_reviews: [0]schema.PersonaReview = .{};
    var reviews: []schema.PersonaReview = no_reviews[0..];
    var ai_run: ?runner_mod.ReviewRun = null;
    defer if (ai_run) |*value| value.deinit();
    var signals_brief: ?[]const u8 = null;
    defer if (signals_brief) |brief| a.free(brief);
    const ai_requested = options.only.len > 0 or options.backend != null or options.model != null or
        options.reasoning_effort != null or options.timeout_explicit;
    const ai_enabled = review_config.auto or ai_requested;
    if (ai_enabled) {
        var resolved_personas = personas.resolve(a, io, source.repoRoot, null, options.only, stderr) catch |err| {
            try stderr.print("matcha review: cannot resolve personas: {s}\n", .{@errorName(err)});
            return .failure;
        };
        defer resolved_personas.deinit(a);
        signals_brief = try signals_pipeline.formatPromptBriefAlloc(
            a,
            &review_signals,
            signals_pipeline.max_prompt_brief_bytes,
        );
        var real_runner = loop_backend.RealBackendRunner{};
        const runner = runner_override orelse real_runner.runner();
        var progress = progress_mod.Progress{ .allocator = a, .io = io, .writer = stderr, .tty = std.Io.File.stderr().isTty(io) catch false };
        ai_run = try runner_mod.runPersonas(a, io, runner, .{
            .checkout_root = checkout_root,
            .repo_root = source.repoRoot,
            .source = source,
            .diff = .{ .rawPatch = repo_range.?.diff.rawPatch, .files = try convertFiles(a, repo_range.?.diff.files) },
            .personas = resolved_personas.items,
            .backend = resolved_config.run.backend,
            .backend_override = options.backend,
            .backend_bin = resolved_config.run.backend_bin,
            .model = resolved_config.run.model,
            .model_override = options.model,
            .reasoning_effort = resolved_config.run.reasoning_effort,
            .reasoning_override = options.reasoning_effort,
            .timeout_seconds = resolved_config.run.turn_timeout_seconds orelse options.timeout_seconds,
            .environment = environment,
            .progress_context = &progress,
            .progress = if (options.quiet or options.json) null else progress_mod.Progress.callback,
            .signals_brief = signals_brief,
        });
        reviews = ai_run.?.reviews;
    }
    const document = try makeDocument(a, io, source, repo_range.?.diff, reviews, review_config, pr_metadata, options.target, review_signals);
    const serialized = try schema.serializeAlloc(a, document);
    const output = try outputPathAlloc(a, document, options.output);
    if (std.fs.path.dirname(output)) |parent| {
        const cwd = std.Io.Dir.cwd();
        if (cwd.openDir(io, parent, .{})) |directory| {
            directory.close(io);
        } else |err| switch (err) {
            error.FileNotFound => try cwd.createDirPath(io, parent),
            else => return err,
        }
    }
    try render_html.writeReviewHtml(io, output, document.title, serialized);
    if (options.json) {
        try writeJsonSummary(allocator, stdout, output, reviews, document.signals);
    } else if (options.quiet) {
        try stdout.print("{s}\n", .{output});
    } else {
        try stdout.print("Review written: {s}\n", .{output});
        try writeSummary(stdout, reviews, document.signals, ai_enabled);
    }
    try stdout.flush();
    const review_exit = exitCodeForReviews(reviews);
    if (options.serve) {
        const directory = std.fs.path.dirname(output) orelse source.repoRoot;
        const serve_output = if (options.quiet or options.json) stderr else stdout;
        if (options.open) {
            var open_context = OpenContext{ .allocator = a, .io = io, .relative_path = try std.fs.path.relativeAlloc(a, directory, null, directory, output), .stderr = stderr };
            const serve_exit = try serve.run(a, io, .{
                .directory = directory,
                .host = "127.0.0.1",
                .port = 0,
                .on_listening_context = &open_context,
                .on_listening = openAtPort,
            }, serve_output, stderr);
            return if (review_exit != .ok) review_exit else serve_exit;
        }
        const serve_exit = try serve.run(a, io, .{
            .directory = directory,
            .host = "127.0.0.1",
            .port = 0,
        }, serve_output, stderr);
        return if (review_exit != .ok) review_exit else serve_exit;
    }
    return review_exit;
}

pub fn exitCodeForReviews(reviews: []const schema.PersonaReview) ExitCode {
    if (reviews.len == 0) return .ok;
    for (reviews) |review| if (review.status == .ok) return .ok;
    return .failure;
}

fn runClean(
    allocator: std.mem.Allocator,
    io: std.Io,
    clean: options_mod.CleanOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    services: ReviewServices,
) !ExitCode {
    const cache_root = if (services.cache_root) |custom|
        try allocator.dupe(u8, custom)
    else
        try worktree.defaultCacheRootAlloc(allocator);
    defer allocator.free(cache_root);

    const repo_root: ?[]u8 = if (clean.all) null else if (clean.repo_root) |root|
        try std.fs.path.resolve(allocator, &.{ ".", root })
    else blk: {
        const cwd = if (services.cwd) |custom|
            try allocator.dupe(u8, custom)
        else
            try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        break :blk try resolveRepoRoot(allocator, io, services.git_program, cwd);
    };
    defer if (repo_root) |root| allocator.free(root);

    const worktree_count = worktree.cleanWorktrees(allocator, io, services.git_program, cache_root, repo_root) catch |err| {
        try stderr.print("matcha review clean: {s}\n", .{@errorName(err)});
        return .failure;
    };
    try stdout.print("Removed {d} cached review worktrees.\n", .{worktree_count});
    return .ok;
}

fn sourceFromRange(allocator: std.mem.Allocator, range: git.ReviewRange) !schema.ReviewSource {
    const commits = try allocator.alloc(schema.CommitSummary, range.commits.len);
    for (range.commits, 0..) |commit, index| commits[index] = .{ .sha = commit.sha, .subject = commit.subject };
    return .{
        .kind = .commit_range,
        .repoRoot = range.repoRoot,
        .checkoutRoot = range.repoRoot,
        .baseRef = range.baseRef,
        .baseSha = range.baseSha,
        .headRef = range.headRef,
        .headSha = range.headSha,
        .prUrl = null,
        .prNumber = null,
        .commits = commits,
    };
}

fn sourceFromPr(allocator: std.mem.Allocator, repo_root: []const u8, checkout_root: []const u8, metadata: review_pr.PrMetadata) !schema.ReviewSource {
    const commits = try allocator.alloc(schema.CommitSummary, metadata.commits.len);
    for (metadata.commits, 0..) |commit, index| commits[index] = .{ .sha = commit.oid, .subject = commit.messageHeadline };
    return .{
        .kind = .pr,
        .repoRoot = repo_root,
        .checkoutRoot = checkout_root,
        .baseRef = metadata.baseRefName,
        .baseSha = metadata.baseRefOid,
        .headRef = metadata.headRefName,
        .headSha = metadata.headRefOid,
        .prUrl = metadata.url,
        .prNumber = metadata.number,
        .commits = commits,
    };
}

fn resolveRepoRoot(allocator: std.mem.Allocator, io: std.Io, git_bin: []const u8, cwd: []const u8) ![]u8 {
    const argv = [_][]const u8{ git_bin, "rev-parse", "--show-toplevel" };
    const result = try std.process.run(allocator, io, .{ .argv = &argv, .cwd = .{ .path = cwd }, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024) });
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        allocator.free(result.stdout);
        return error.NotRepository;
    }
    const trimmed = std.mem.trim(u8, result.stdout, "\r\n");
    const root = try allocator.dupe(u8, trimmed);
    allocator.free(result.stdout);
    return root;
}

fn pathExists(io: std.Io, file_path: []const u8) bool {
    std.debug.assert(file_path.len > 0);
    std.Io.Dir.cwd().access(io, file_path, .{}) catch return false;
    return true;
}

fn convertFiles(allocator: std.mem.Allocator, files: []const git.DiffFileSummary) ![]schema.DiffFileSummary {
    const result = try allocator.alloc(schema.DiffFileSummary, files.len);
    for (files, 0..) |file, index| {
        result[index] = .{
            .oldPath = file.oldPath,
            .newPath = file.newPath,
            .status = switch (file.status) {
                .added => .added,
                .deleted => .deleted,
                .renamed => .renamed,
                .copied => .copied,
                .modified, .type_changed, .unmerged, .unknown => .modified,
            },
            .additions = @intCast(@min(file.additions, std.math.maxInt(u32))),
            .deletions = @intCast(@min(file.deletions, std.math.maxInt(u32))),
        };
    }
    return result;
}

fn makeDocument(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: schema.ReviewSource,
    diff: git.DiffDocument,
    reviews: []schema.PersonaReview,
    review_config: signals_config.ReviewConfig,
    metadata: ?std.json.Parsed(review_pr.PrMetadata),
    target: []const u8,
    signals: signals_schema.ReviewSignals,
) !schema.ReviewDocument {
    std.debug.assert(review_config.history.days > 0);
    std.debug.assert(review_config.history.max_commits > 0);
    const subject = if (source.commits.len > 0) source.commits[0].subject else "";
    const fallback_title = if (subject.len > 0) subject else try std.fmt.allocPrint(allocator, "Review {s}", .{source.headSha[0..@min(8, source.headSha.len)]});
    const title = if (metadata) |pr| pr.value.title else if (source.commits.len > 0) fallback_title else target;
    const id = try buildId(allocator, std.fs.path.basename(source.repoRoot), source.headSha);
    const generated = try generatedAtAlloc(allocator, io);
    return .{
        .schemaVersion = 2,
        .id = id,
        .title = title,
        .project = std.fs.path.basename(source.repoRoot),
        .generatedAt = generated,
        .source = source,
        .diff = .{ .rawPatch = diff.rawPatch, .files = try convertFiles(allocator, diff.files) },
        .reviews = reviews,
        .signals = signals,
    };
}

fn generatedAtAlloc(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const now: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toSeconds()));
    const epoch = std.time.epoch.EpochSeconds{ .secs = now };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn buildId(allocator: std.mem.Allocator, project: []const u8, sha: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (project) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            try result.append(allocator, std.ascii.toLower(byte));
        } else if (result.items.len > 0 and result.items[result.items.len - 1] != '-') {
            try result.append(allocator, '-');
        }
    }
    try result.appendSlice(allocator, "-");
    try result.appendSlice(allocator, sha[0..@min(sha.len, 8)]);
    return result.toOwnedSlice(allocator);
}

fn outputPathAlloc(allocator: std.mem.Allocator, document: schema.ReviewDocument, selected: ?[]const u8) ![]u8 {
    if (selected) |path| return std.fs.path.resolve(allocator, &.{ ".", path });
    const timestamp = try timestampSlugAlloc(allocator, document.generatedAt);
    defer allocator.free(timestamp);
    return std.fmt.allocPrint(allocator, "{s}/dist/review_{s}_{s}.html", .{ document.source.repoRoot, document.id, timestamp });
}

fn timestampSlugAlloc(allocator: std.mem.Allocator, timestamp: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (timestamp) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            try result.append(allocator, std.ascii.toLower(byte));
        } else if (byte == '-' or byte == ':') {
            try result.append(allocator, if (byte == ':') '-' else byte);
        }
    }
    return result.toOwnedSlice(allocator);
}

fn writeSummary(
    writer: *std.Io.Writer,
    reviews: []const schema.PersonaReview,
    signals: ?signals_schema.ReviewSignals,
    ai_enabled: bool,
) !void {
    if (signals) |value| {
        try writer.print(
            "Signals: {d} high, {d} medium, {d} low, {d} noise, {d} promoted\n",
            .{
                value.summary.highRiskFiles,
                value.summary.mediumRiskFiles,
                value.summary.lowRiskFiles,
                value.summary.noiseFiles,
                value.items.len,
            },
        );
    }
    if (!ai_enabled) {
        try writer.writeAll("AI review: off (set review.auto, pass --only, or choose --backend)\n");
    }
    for (reviews) |review| {
        try writer.print("{s}: {s} ({d} findings)", .{ review.personaName, @tagName(review.status), review.findings.len });
        if (review.errorMessage) |message| try writer.print(" — {s}", .{message});
        try writer.writeByte('\n');
    }
}

fn writeJsonSummary(allocator: std.mem.Allocator, writer: *std.Io.Writer, output: []const u8, reviews: []const schema.PersonaReview, signals: ?signals_schema.ReviewSignals) !void {
    const SummaryReview = struct { personaId: []const u8, status: []const u8, findings: usize, errorMessage: ?[]const u8 };
    const Summary = struct { output: []const u8, signals: ?signals_schema.ReviewSignals, reviews: []SummaryReview };
    const items = try allocator.alloc(SummaryReview, reviews.len);
    defer allocator.free(items);
    for (reviews, 0..) |review, index| items[index] = .{ .personaId = review.personaId, .status = @tagName(review.status), .findings = review.findings.len, .errorMessage = review.errorMessage };
    const bytes = try std.json.Stringify.valueAlloc(allocator, Summary{ .output = output, .signals = signals, .reviews = items }, .{});
    defer allocator.free(bytes);
    try writer.writeAll(bytes);
    try writer.writeAll("\n");
}

const OpenContext = struct { allocator: std.mem.Allocator, io: std.Io, relative_path: []const u8, stderr: *std.Io.Writer };

fn openAtPort(context: ?*anyopaque, port: u16) !void {
    const open_context: *OpenContext = @ptrCast(@alignCast(context.?));
    const encoded = try serve_routes.encodeArtifactPath(open_context.allocator, open_context.relative_path);
    defer open_context.allocator.free(encoded);
    const url = try std.fmt.allocPrint(open_context.allocator, "http://127.0.0.1:{d}/artifacts/{s}", .{ port, encoded });
    defer open_context.allocator.free(url);
    const opener = if (@import("builtin").os.tag == .macos) "open" else "xdg-open";
    const browser = std.process.run(open_context.allocator, open_context.io, .{ .argv = &.{ opener, url }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch |err| {
        try open_context.stderr.print("matcha review: cannot open browser: {s}\n", .{@errorName(err)});
        return err;
    };
    open_context.allocator.free(browser.stdout);
    open_context.allocator.free(browser.stderr);
}

pub fn writeHelp(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        "Usage: matcha review <start-commit|pr-url> [options]\n" ++
            "       matcha review clean [--all] [--repo path]\n" ++
            "  -o, --output <path>       Review HTML output path\n" ++
            "  --only <ids>              Comma-separated persona IDs (enables AI review)\n" ++
            "  --backend <codex|droid|agy> Default reviewer backend (enables AI review)\n" ++
            "  --model <name>            Default model (enables AI review)\n" ++
            "  --reasoning <level>       Default reasoning effort (enables AI review)\n" ++
            "  --timeout <seconds>       Per-persona timeout (default 300, enables AI review)\n" ++
            "  --serve                   Serve artifact directory after review\n" ++
            "  --open                    Serve artifact and open browser\n" ++
            "  --quiet | --json          Select concise output format\n" ++
            "Defaults to deterministic-only signals; --only or an AI flag enables persona review.\n",
    );
}
