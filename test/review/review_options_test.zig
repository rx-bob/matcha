const std = @import("std");
const subject = @import("../../src/review/review_options.zig");

test "review options parse flags and split persona IDs" {
    const parsed = subject.parse(std.testing.allocator, &.{ "main", "--only", "security, correctness", "--backend=droid", "--model", "m", "--reasoning", "high", "--timeout=42", "-o", "out.html", "--open", "--json" });
    const value = switch (parsed) {
        .ok => |command| command.review,
        .err => return error.UnexpectedParseError,
    };
    defer subject.deinit(std.testing.allocator, .{ .review = value });
    try std.testing.expectEqualStrings("main", value.target);
    try std.testing.expectEqualStrings("security", value.only[0]);
    try std.testing.expectEqualStrings("correctness", value.only[1]);
    try std.testing.expectEqual(subject.BackendKind.droid, value.backend.?);
    try std.testing.expectEqual(@as(u64, 42), value.timeout_seconds);
    try std.testing.expect(value.open and value.serve and value.json);
}

test "review options reject invalid backend timeout output mode and missing target" {
    try std.testing.expect(switch (subject.parse(std.testing.allocator, &.{ "main", "--backend", "nope" })) {
        .err => |err| err == error.InvalidBackend,
        else => false,
    });
    try std.testing.expect(switch (subject.parse(std.testing.allocator, &.{ "main", "--timeout=0" })) {
        .err => |err| err == error.InvalidTimeout,
        else => false,
    });
    try std.testing.expect(switch (subject.parse(std.testing.allocator, &.{ "main", "--quiet", "--json" })) {
        .err => |err| err == error.ConflictingOutputModes,
        else => false,
    });
    try std.testing.expect(switch (subject.parse(std.testing.allocator, &.{})) {
        .err => |err| err == error.MissingTarget,
        else => false,
    });
}

test "review clean accepts repository scope and all switch" {
    const parsed = subject.parse(std.testing.allocator, &.{ "clean", "--all" });
    const clean = switch (parsed) {
        .ok => |command| command.clean,
        .err => return error.UnexpectedParseError,
    };
    try std.testing.expect(clean.all);
}
