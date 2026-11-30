const std = @import("std");
const subject = @import("../../src/review/review_runner.zig");
const personas = @import("../../src/review/review_personas.zig");

test "JSON extractor handles raw fenced and prose wrapped responses" {
    try std.testing.expectEqualStrings("{\"summary\":\"ok\",\"findings\":[]}", subject.extractJson("{\"summary\":\"ok\",\"findings\":[]}").?);
    try std.testing.expectEqualStrings("{\"summary\":\"ok\",\"findings\":[]}", subject.extractJson("```json\n{\"summary\":\"ok\",\"findings\":[]}\n```\n").?);
    try std.testing.expectEqualStrings("{\"summary\":\"ok\",\"findings\":[]}", subject.extractJson("Result:\n{\"summary\":\"ok\",\"findings\":[]}\nDone").?);
    try std.testing.expect(subject.extractJson("no JSON") == null);
}

test "read-only argv enforces each supported backend permission boundary" {
    const codex = try subject.buildReadOnlyArgv(std.testing.allocator, .codex, "model-x", null, "/tmp/prompt.md", null);
    defer freeArgv(codex);
    try std.testing.expect(contains(codex, "--sandbox"));
    try std.testing.expect(contains(codex, "read-only"));
    const droid = try subject.buildReadOnlyArgv(std.testing.allocator, .droid, "model-x", null, "/tmp/prompt.md", null);
    defer freeArgv(droid);
    try std.testing.expect(contains(droid, "--only-tools"));
    try std.testing.expect(contains(droid, "Read,Glob,Grep"));
    try std.testing.expect(!contains(droid, "--auto"));
    const agy = try subject.buildReadOnlyArgv(std.testing.allocator, .agy, "model-x", null, "/tmp/prompt.md", null);
    defer freeArgv(agy);
    try std.testing.expect(contains(agy, "plan"));
    try std.testing.expect(contains(agy, "--settings"));
    try std.testing.expect(contains(agy, "--input-format"));
    try std.testing.expect(contains(agy, "--disable-slash-commands"));
    try std.testing.expect(containsFragment(agy, "write_file(*)"));
    try std.testing.expect(containsFragment(agy, "command(*)"));
    try std.testing.expect(containsFragment(agy, "\"allowNonWorkspaceAccess\":false"));
    try std.testing.expect(contains(codex, "--ignore-user-config"));
    try std.testing.expect(contains(codex, "--ephemeral"));
    try std.testing.expect(contains(codex, "mcp_servers={}"));
}

test "explicit CLI settings override persona frontmatter" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const request: subject.RunRequest = .{
        .checkout_root = "/checkout",
        .repo_root = "/repo",
        .source = .{ .kind = .commit_range, .repoRoot = "/repo", .checkoutRoot = "/repo", .baseRef = "main", .baseSha = "a", .headRef = "HEAD", .headSha = "b", .prUrl = null, .prNumber = null, .commits = &.{} },
        .diff = .{ .rawPatch = "patch", .files = &.{} },
        .personas = &.{},
        .backend = .codex,
        .backend_override = .agy,
        .model = "configured-model",
        .model_override = "cli-model",
        .reasoning_effort = "low",
        .reasoning_override = "high",
        .environment = &environment,
    };
    const persona: personas.Persona = .{
        .id = "security",
        .name = "Security",
        .description = "Review security",
        .backend = .droid,
        .model = "persona-model",
        .reasoning_effort = "medium",
        .prompt = "Review defensively.",
    };
    const resolved = subject.resolveSettings(persona, request);
    try std.testing.expectEqual(personas.BackendKind.agy, resolved.backend);
    try std.testing.expectEqualStrings("cli-model", resolved.model);
    try std.testing.expectEqualStrings("high", resolved.reasoning_effort.?);
}

test "switching reviewer backends drops incompatible configured and persona defaults" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const request: subject.RunRequest = .{
        .checkout_root = "/fixture",
        .repo_root = "/fixture",
        .source = undefined,
        .diff = .{ .rawPatch = "", .files = &.{} },
        .personas = &.{},
        .backend = .droid,
        .backend_override = .codex,
        .model = "droid-provider-model",
        .reasoning_effort = "medium",
        .environment = &environment,
    };
    const persona: personas.Persona = .{
        .id = "correctness",
        .name = "Correctness",
        .description = "Review behavior",
        .backend = .droid,
        .model = "droid-persona-model",
        .reasoning_effort = "high",
        .prompt = "Review behavior.",
    };
    const resolved = subject.resolveSettings(persona, request);
    try std.testing.expectEqual(personas.BackendKind.codex, resolved.backend);
    try std.testing.expectEqualStrings("default", resolved.model);
    try std.testing.expectEqual(@as(?[]const u8, null), resolved.reasoning_effort);
}

fn contains(values: []const []const u8, expected: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, expected)) return true;
    return false;
}

fn containsFragment(values: []const []const u8, expected: []const u8) bool {
    for (values) |value| if (std.mem.indexOf(u8, value, expected) != null) return true;
    return false;
}

fn freeArgv(values: [][]const u8) void {
    for (values) |value| std.testing.allocator.free(value);
    std.testing.allocator.free(values);
}

const backend = @import("../../src/loop/loop_backend.zig");

const ConcurrentRunner = struct {
    entered: std.atomic.Value(usize) = .init(0),
    all_entered: std.Io.Event = .unset,

    fn turn(context: *anyopaque, request: backend.TurnRequest) !backend.TurnExecutionResult {
        const self: *ConcurrentRunner = @ptrCast(@alignCast(context));
        if (!contains(request.argv, "read-only")) return error.MissingSandbox;
        const entered = self.entered.fetchAdd(1, .acq_rel) + 1;
        if (entered == subject.max_concurrency) self.all_entered.set(request.io);
        try self.all_entered.waitTimeout(request.io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });

        const timed_out = std.mem.startsWith(u8, request.loop_id, "review-timeout-");
        const malformed = std.mem.startsWith(u8, request.loop_id, "review-malformed-");
        const text = try request.allocator.dupe(u8, if (malformed) "not JSON" else "{\"summary\":\"Checked changes\",\"findings\":[]}");
        errdefer request.allocator.free(text);
        return .{
            .allocator = request.allocator,
            .exit_code = if (timed_out) -1 else 0,
            .session_id = null,
            .tokens_used = 0,
            .last_assistant_text = text,
            .stderr_tail = &.{},
            .was_interrupted = false,
            .timed_out = timed_out,
        };
    }
};

test "review fan-out overlaps four personas and preserves ordered partial results" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var mock: ConcurrentRunner = .{};
    const requested = [_]personas.Persona{
        .{ .id = "first", .name = "First", .description = "Checks first", .prompt = "Review defensively." },
        .{ .id = "timeout", .name = "Timeout", .description = "Checks second", .prompt = "Review defensively." },
        .{ .id = "malformed", .name = "Malformed", .description = "Checks third", .prompt = "Review defensively." },
        .{ .id = "fourth", .name = "Fourth", .description = "Checks fourth", .prompt = "Review defensively." },
    };
    var result = try subject.runPersonas(allocator, io, .{ .context = &mock, .runTurnFn = ConcurrentRunner.turn }, .{
        .checkout_root = "/fixture",
        .repo_root = "/fixture",
        .source = .{
            .kind = .commit_range,
            .repoRoot = "/fixture",
            .checkoutRoot = "/fixture",
            .baseRef = "main",
            .baseSha = "base",
            .headRef = "HEAD",
            .headSha = "head",
            .commits = &.{},
        },
        .diff = .{ .rawPatch = "patch", .files = &.{} },
        .personas = &requested,
        .environment = &environment,
    });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 4), mock.entered.load(.acquire));
    for (result.reviews, requested) |review, persona| try std.testing.expectEqualStrings(persona.id, review.personaId);
    try std.testing.expectEqual(.ok, result.reviews[0].status);
    try std.testing.expectEqual(.timed_out, result.reviews[1].status);
    try std.testing.expectEqual(.failed, result.reviews[2].status);
    try std.testing.expectEqual(.ok, result.reviews[3].status);
}

test "review diagnostics classify bounded backend stderr without copying credentials" {
    const hint = subject.backendFailureHint("ERROR: Unauthorized API key secret-fixture-token");
    try std.testing.expect(std.mem.indexOf(u8, hint, "authentication") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint, "secret-fixture-token") == null);
    try std.testing.expect(std.mem.indexOf(u8, subject.backendFailureHint("Unknown model"), "--model") != null);
}
