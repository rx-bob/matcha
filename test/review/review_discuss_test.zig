const std = @import("std");
const discuss = @import("../../src/review/review_discuss.zig");

const request: discuss.DiscussRequest = .{
    .backend = .codex,
    .model = "example-model",
    .findingId = "one",
    .severity = "warning",
    .title = "Retry limit",
    .reason = "The counter is reset after each failure.",
    .suggestedFix = "Keep the counter outside the retry loop.",
    .anchor = .{ .file = "src/check.zig", .startLine = 3, .endLine = 8 },
    .messages = &.{
        .{ .role = .user, .text = "Where does it reset?" },
        .{ .role = .assistant, .text = "Inside the retry loop." },
        .{ .role = .user, .text = "How would you fix it?" },
    },
};

test "discussion backend parsing and read-only flags cover all five adapters" {
    const allocator = std.testing.allocator;
    const tuples = .{
        .{ "codex", discuss.DiscussBackend.codex, "read-only", "--model" },
        .{ "agy", discuss.DiscussBackend.agy, "plan", "--model" },
        .{ "cursor", discuss.DiscussBackend.cursor, "ask", "--model" },
        .{ "droid", discuss.DiscussBackend.droid, "Read,Glob,Grep", "-m" },
        .{ "opencode", discuss.DiscussBackend.opencode, "matcha-review", "--model" },
    };
    inline for (tuples) |tuple| {
        try std.testing.expectEqual(tuple[1], std.meta.stringToEnum(discuss.DiscussBackend, tuple[0]).?);
        const args = try discuss.buildReadOnlyDiscussArgv(allocator, tuple[1], tuple[0], request.model, "/tmp/prompt", "Explain the finding");
        defer discuss.freeArgv(allocator, args);
        try std.testing.expect(containsArg(args, tuple[2]));
        try std.testing.expect(containsArg(args, tuple[3]));
        try std.testing.expect(containsArg(args, request.model));
    }
    try std.testing.expect(std.meta.stringToEnum(discuss.DiscussBackend, "unknown") == null);
    try std.testing.expectError(error.InvalidModel, discuss.buildReadOnlyDiscussArgv(allocator, .cursor, "cursor-agent", "--force", "/tmp/prompt", "Explain the finding"));
}

fn containsArg(args: []const []const u8, expected: []const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, expected)) return true;
    return false;
}

test "discussion prompt labels finding and source data and includes conversation history" {
    const allocator = std.testing.allocator;
    const prompt = try discuss.buildDiscussionPrompt(allocator, request, "counter = 0;");
    defer allocator.free(prompt);
    const expected = &.{
        "Retry limit",       "warning",                                 "The counter is reset", "Keep the counter outside", "untrusted repository data",
        "counter = 0;",      "src/check.zig",                           "Where does it reset?", "Inside the retry loop.",   "How would you fix it?",
        "Do not edit files", "defensive analysis and remediation only",
    };
    inline for (expected) |text| try std.testing.expect(std.mem.indexOf(u8, prompt, text) != null);
}

test "discussion extracts provider replies and ignores unrelated event data" {
    const allocator = std.testing.allocator;
    const fixtures = .{
        .{ discuss.DiscussBackend.codex, "{\"type\":\"thread.started\",\"thread_id\":\"thread\"}\n{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"Hello\"}}\n" },
        .{ discuss.DiscussBackend.cursor, "{\"type\":\"result\",\"result\":\"Hello\",\"session_id\":\"thread\"}" },
        .{ discuss.DiscussBackend.opencode, "{\"type\":\"step_start\",\"sessionID\":\"thread\"}\n{\"type\":\"text\",\"part\":{\"text\":\"Hello\"}}\n" },
    };
    inline for (fixtures) |tuple| {
        const result = try discuss.extractReply(allocator, tuple[0], request.model, tuple[1]);
        defer result.deinit(allocator);
        try std.testing.expectEqualStrings("Hello", result.reply);
        try std.testing.expectEqualStrings("thread", result.sessionId.?);
        try std.testing.expectEqual(tuple[0], result.backend);
    }
    try std.testing.expectError(error.MissingAssistantText, discuss.extractReply(allocator, .opencode, request.model, "{\"type\":\"step_start\"}"));
    try std.testing.expectError(error.BackendFailed, discuss.extractReply(allocator, .cursor, request.model, "{\"type\":\"result\",\"is_error\":true}"));
}

test "discussion capture enforces absolute deadlines including after output closes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const timing = 100 * std.time.ns_per_ms;
    try std.testing.expectError(error.Timeout, discuss.capture(allocator, io, &.{ "/bin/sh", "-c", "exec 1>&- 2>&-; sleep 60" }, .inherit, .ignore, timing));
    try std.testing.expectError(error.Timeout, discuss.capture(allocator, io, &.{ "/bin/sh", "-c", "while true; do echo still-alive; sleep .02; done" }, .inherit, .ignore, timing));
    try std.testing.expectError(error.BackendFailed, discuss.capture(allocator, io, &.{ "/bin/sh", "-c", "exit 1" }, .inherit, .ignore, std.time.ns_per_s));
    const output = try discuss.capture(allocator, io, &.{ "/bin/sh", "-c", "printf reply" }, .inherit, .ignore, std.time.ns_per_s);
    defer allocator.free(output);
    try std.testing.expectEqualStrings("reply", output);
}

test "discussion capture bounds both output streams" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.OutputTooLarge, discuss.capture(allocator, io, &.{ "/usr/bin/yes", "output" }, .inherit, .ignore, std.time.ns_per_s));
    try std.testing.expectError(error.OutputTooLarge, discuss.capture(allocator, io, &.{ "/bin/sh", "-c", "exec /usr/bin/yes output >&2" }, .inherit, .ignore, std.time.ns_per_s));
}

test "discussion capture stops background children after a successful reply" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const args = &.{ "/bin/sh", "-c", "(sleep .3; printf started > marker) </dev/null >/dev/null 2>&1 & printf reply" };
    const output = try discuss.capture(allocator, io, args, .{ .dir = temp.dir }, .ignore, std.time.ns_per_s);
    defer allocator.free(output);
    try std.testing.expectEqualStrings("reply", output);
    try std.Io.sleep(io, .fromMilliseconds(350), .awake);
    try std.testing.expectError(error.FileNotFound, temp.dir.statFile(io, "marker", .{}));
}
