const std = @import("std");
const subject = @import("../src/plan_read.zig");
const PlanReadError = subject.PlanReadError;
const parsePlanReadInput = subject.parsePlanReadInput;
const path = subject.path;

test "detects raw plan JSON" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/plan.json",
        .{tmp.sub_path},
    );
    defer allocator.free(input_path);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "plan.json",
        .data = "{\"title\":\"Plan Fixture\",\"schemaVersion\":1}\n",
    });

    var document = try parsePlanReadInput(std.testing.io, allocator, &.{input_path});
    defer document.deinit(allocator);

    try std.testing.expectEqualStrings("Plan Fixture", document.title);
    try std.testing.expect(std.mem.indexOf(u8, document.raw, "\"Plan Fixture\"") != null);
}

test "extracts plan JSON from generated plan HTML" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/plan.html",
        .{tmp.sub_path},
    );
    defer allocator.free(input_path);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "plan.html",
        .data = "<html><body>\n" ++
            "  <script type=\"application/json\" id=\"plan-data\">\n" ++
            "    {\"title\":\"HTML Fixture\",\"schemaVersion\":1}\n" ++
            "  </script>\n</body></html>\n",
    });

    var document = try parsePlanReadInput(std.testing.io, allocator, &.{input_path});
    defer document.deinit(allocator);

    try std.testing.expectEqualStrings("HTML Fixture", document.title);
    try std.testing.expect(std.mem.indexOf(u8, document.raw, "\"title\":\"HTML Fixture\"") != null);
}

test "rejects missing and extra plan read arguments" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(
        PlanReadError.missing_path,
        parsePlanReadInput(std.testing.io, allocator, &.{}),
    );
    try std.testing.expectError(
        PlanReadError.extra_arguments,
        parsePlanReadInput(std.testing.io, allocator, &.{ "one.json", "two.json" }),
    );
    try std.testing.expectError(
        PlanReadError.invalid_argument,
        parsePlanReadInput(std.testing.io, allocator, &.{"--output"}),
    );
}

test "rejects unsupported plan read input" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/unsupported.txt",
        .{tmp.sub_path},
    );
    defer allocator.free(input_path);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "unsupported.txt",
        .data = "this is not json",
    });

    try std.testing.expectError(
        PlanReadError.unsupported_input,
        parsePlanReadInput(std.testing.io, allocator, &.{input_path}),
    );
}
