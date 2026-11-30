const std = @import("std");
const subject = @import("../../src/review/review_progress.zig");
const runner = @import("../../src/review/review_runner.zig");

test "progress formatter emits concise non tty transitions" {
    const started = try subject.formatEvent(std.testing.allocator, .{ .persona_id = "security", .persona_name = "Security", .status = .started }, false);
    defer std.testing.allocator.free(started);
    try std.testing.expectEqualStrings("[Security] running (default)…\n", started);
    const done = try subject.formatEvent(std.testing.allocator, .{ .persona_id = "security", .persona_name = "Security", .status = .completed, .model = "gpt-5.4", .elapsed_ms = 12, .findings = 2 }, false);
    defer std.testing.allocator.free(done);
    try std.testing.expectEqualStrings("[Security] done (gpt-5.4, 12ms, 2 findings)\n", done);
}

test "progress formatter marks terminal refreshes" {
    const text = try subject.formatEvent(std.testing.allocator, .{ .persona_id = "security", .persona_name = "Security", .status = .failed }, true);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "\r"));
    try std.testing.expect(std.mem.indexOf(u8, text, "failed") != null);
    _ = runner.ProgressStatus.started;
}
