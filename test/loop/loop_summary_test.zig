const std = @import("std");
const subject = @import("../../src/loop/loop_summary.zig");
const brief = subject.brief;
const render = subject.render;

test "summary retains worker accomplishments across a verifier reply" {
    const allocator = std.testing.allocator;
    const result = try render(
        allocator,
        .{
            .id = "loop",
            .backend = .codex,
            .cwd = ".",
            .objective = "fix",
            .started_at_ms = 0,
            .updated_at_ms = 0,
            .completion_summary = "Checks passed.",
        },
        "{\"turn\":1,\"role\":\"worker\",\"backend\":\"codex\",\"outcome\":\"complete\"," ++
            "\"summary\":\"Fixed the leak. Regression checks passed.\"}\n" ++
            "{\"turn\":2,\"role\":\"verifier\",\"backend\":\"codex\",\"outcome\":\"verifier" ++
            "_pass\"," ++
            "\"summary\":\"Looks good.\"}",
    );
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Fixed the leak. Regression checks passed.", result);
}

test "summary handles missing history and limits long agent reports" {
    const allocator = std.testing.allocator;
    const result = try render(
        allocator,
        .{
            .id = "loop",
            .backend = .codex,
            .cwd = ".",
            .objective = "fix",
            .started_at_ms = 0,
            .updated_at_ms = 0,
        },
        "bad json\n",
    );
    defer allocator.free(result);
    try std.testing.expectEqualStrings(
        "No work summary was recorded before the loop stopped.",
        result,
    );
    const words: [100][5]u8 = @splat("word ".*);
    const short = try brief(allocator, std.mem.asBytes(&words));
    defer allocator.free(short);
    try std.testing.expect(short.len < 410);
    try std.testing.expect(std.mem.endsWith(u8, short, "…"));
}
