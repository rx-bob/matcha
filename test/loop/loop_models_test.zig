const std = @import("std");
const subject = @import("../../src/loop/loop_models.zig");
const Catalog = subject.Catalog;
const Model = subject.Model;
const load = subject.load;
const options = subject.options;
const parseCodex = subject.parseCodex;

test "codex model parsing releases partial allocations" {
    const json = "{\"models\":[{\"slug\":\"model-a\",\"display_name\":\"Model " ++
        "A\"},{\"slug\":\"model-b\",\"display_name\":\"Model B\"}]}";
    var saw_success = false;
    for (0..32) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        var catalog: Catalog = .{};
        parseCodex(failing.allocator(), &catalog, json) catch {};
        catalog.deinit(failing.allocator());
        if (!failing.has_induced_failure) saw_success = true;
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_success) break;
    }
    try std.testing.expect(saw_success);
}

test "custom executable model discovery preserves literal path and adapter arguments" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const filename = "discovery helper; literal 'quote' $dollar";
    {
        const file = try tmp.dir.createFile(io, filename, .{ .permissions = .executable_file });
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\#!/bin/sh
            \\if [ "$#" = 2 ] && [ "$1" = debug ] && [ "$2" = models ]; then
            \\  printf '%s\n' '{"models":[{"slug":"custom-codex","display_name":"Custom Codex"}]}'
            \\elif [ "$#" = 2 ] && [ "$1" = exec ] && [ "$2" = --help ]; then
            \\  printf 'Available Models:\n  custom-droid  Custom Droid\n'
            \\elif [ "$#" = 1 ] && [ "$1" = models ]; then
            \\  printf 'custom-agy\tCustom Agy\n'
            \\else
            \\  exit 4
            \\fi
            \\
        );
    }
    const executable = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/{s}",
        .{ tmp.sub_path, filename },
    );
    defer allocator.free(executable);
    const cases = [_]struct { backend: options.BackendKind, expected: []const u8 }{
        .{ .backend = .codex, .expected = "custom-codex" },
        .{ .backend = .droid, .expected = "custom-droid" },
        .{ .backend = .agy, .expected = "custom-agy" },
    };
    for (cases) |case| {
        var catalog = try load(allocator, io, case.backend, executable);
        defer catalog.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), catalog.items.items.len);
        try std.testing.expectEqualStrings(case.expected, catalog.items.items[0].id);
    }
}
