const std = @import("std");
const subject = @import("../../src/loop/loop_models.zig");
const Catalog = subject.Catalog;
const Model = subject.Model;
const load = subject.load;
const options = subject.options;
const parseCodex = subject.parseCodex;
const resolveContextWindow = subject.resolveContextWindow;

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

test "Codex context window parsing tolerates entries without metadata" {
    const json = "{\"models\":[{\"slug\":\"with-window\",\"display_name\":\"Window\"," ++
        "\"context_window\":500000},{\"slug\":\"without-window\",\"display_name\":\"No Window\"}]}";
    var catalog: Catalog = .{};
    defer catalog.deinit(std.testing.allocator);
    try parseCodex(std.testing.allocator, &catalog, json);
    try std.testing.expectEqual(@as(usize, 2), catalog.items.items.len);
    try std.testing.expectEqual(@as(?u64, 500_000), catalog.items.items[0].context_window);
    try std.testing.expectEqual(@as(?u64, null), catalog.items.items[1].context_window);
}

test "context window resolution follows override catalog family and fallback priority" {
    var catalog: Catalog = .{};
    defer catalog.deinit(std.testing.allocator);
    try catalog.items.append(std.testing.allocator, .{
        .id = try std.testing.allocator.dupe(u8, "catalog-model"),
        .name = try std.testing.allocator.dupe(u8, "Catalog Model"),
        .context_window = 620_000,
    });
    const cases = [_]struct {
        override: ?u64,
        model_id: ?[]const u8,
        tokens: u64,
        source: subject.ContextWindowSource,
    }{
        .{ .override = 123_000, .model_id = "claude-opus", .tokens = 123_000, .source = .explicit },
        .{ .override = null, .model_id = "catalog-model", .tokens = 620_000, .source = .catalog },
        .{ .override = null, .model_id = "claude-opus", .tokens = 200_000, .source = .family },
        .{ .override = null, .model_id = "GEMINI-2.5", .tokens = 1_000_000, .source = .family },
        .{ .override = null, .model_id = "gpt-6-codex", .tokens = 500_000, .source = .family },
        .{ .override = null, .model_id = "gpt-5.1", .tokens = 400_000, .source = .family },
        .{ .override = null, .model_id = "unknown", .tokens = 300_000, .source = .fallback },
    };
    for (cases) |case| {
        const resolved = resolveContextWindow(case.override, &catalog, case.model_id);
        try std.testing.expectEqual(case.tokens, resolved.tokens);
        try std.testing.expectEqual(case.source, resolved.source);
    }
}

test "Codex model discovery is bounded when the CLI hangs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "hung-codex", .{ .permissions = .executable_file });
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\#!/bin/sh
            \\exec sleep 10
            \\
        );
    }
    const executable = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/hung-codex",
        .{tmp.sub_path},
    );
    defer allocator.free(executable);
    var catalog = try subject.load(allocator, io, .codex, executable);
    defer catalog.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), catalog.items.items.len);
}
