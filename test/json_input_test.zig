const std = @import("std");
const subject = @import("../src/json_input.zig");
const DocumentParseError = subject.DocumentParseError;
const readJsonDocument = subject.readJsonDocument;

test "reads JSON and extracts title" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(allocator, "{s}/plan.json", .{tmp.dir.path.?});
    defer allocator.free(input_path);

    try tmp.dir.writeFile("plan.json", "{\"title\":\"Input Fixture\",\"extra\":true}\n");

    var parsed = try readJsonDocument(std.testing.io, allocator, input_path);
    defer parsed.deinit(allocator);

    try std.testing.expectEqualStrings("Input Fixture", parsed.title);
    try std.testing.expect(parsed.data == .object);
    try std.testing.expect(parsed.raw.len > 0);
}

test "reads map JSON and extracts title" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(allocator, "{s}/map.json", .{tmp.dir.path.?});
    defer allocator.free(input_path);

    try tmp.dir.writeFile("map.json", "{\"title\":\"Map Fixture\",\"elements\":[]}\n");

    var parsed = try readJsonDocument(std.testing.io, allocator, input_path);
    defer parsed.deinit(allocator);

    try std.testing.expectEqualStrings("Map Fixture", parsed.title);
    try std.testing.expect(parsed.data == .object);
    try std.testing.expect(std.mem.indexOf(u8, parsed.raw, "\"elements\"") != null);
}

test "returns error for malformed JSON" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(allocator, "{s}/bad.json", .{tmp.dir.path.?});
    defer allocator.free(input_path);

    try tmp.dir.writeFile("bad.json", "not json");

    try std.testing.expectError(
        DocumentParseError.InvalidJson,
        readJsonDocument(std.testing.io, allocator, input_path),
    );
}
