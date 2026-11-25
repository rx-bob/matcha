const std = @import("std");
const subject = @import("../src/path.zig");
const expandHomePath = subject.expandHomePath;
const getHome = subject.getHome;
const hasParentDirectory = subject.hasParentDirectory;
const isHomeRelative = subject.isHomeRelative;
const parentDirectory = subject.parentDirectory;

test "detects home-relative paths" {
    try std.testing.expect(isHomeRelative("~"));
    try std.testing.expect(isHomeRelative("~/plans/input.json"));
    try std.testing.expect(!isHomeRelative("/tmp/input.json"));
}

test "expands home path with HOME when available" {
    const home = getHome(std.testing.allocator) catch return;
    defer std.testing.allocator.free(home);
    const expanded = try expandHomePath(std.testing.allocator, "~/plans/input.json");
    defer std.testing.allocator.free(expanded);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "{s}/plans/input.json", .{home});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, expanded);
}

test "detects parent directories" {
    try std.testing.expect(hasParentDirectory("dist/plan.html"));
    try std.testing.expect(!hasParentDirectory("plan.html"));
}

test "extracts parent directory for both separator styles" {
    try std.testing.expectEqualStrings("dist", parentDirectory("dist/plan.html").?);
    try std.testing.expectEqualStrings("out\\nested", parentDirectory("out\\nested\\plan.html").?);
}
