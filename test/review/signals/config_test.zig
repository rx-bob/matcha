const std = @import("std");
const config = @import("../../../src/review/signals/config.zig");

fn joinAlloc(allocator: std.mem.Allocator, root: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ root, name });
}

fn writeJson(tmp: *std.testing.TmpDir, name: []const u8, body: []const u8) !void {
    std.debug.assert(name.len > 0);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = body });
}

fn expectDefaults(cfg: config.ReviewConfig) !void {
    try std.testing.expectEqual(false, cfg.auto);
    try std.testing.expectEqual(@as(u32, 365), cfg.history.days);
    try std.testing.expectEqual(@as(u32, 2000), cfg.history.max_commits);
    try std.testing.expectEqual(@as(u32, 5), cfg.thresholds.cyclomatic_delta);
    try std.testing.expectEqual(@as(u32, 15), cfg.thresholds.cyclomatic_max);
    try std.testing.expectEqual(@as(u32, 4), cfg.thresholds.nesting_min);
    try std.testing.expectEqual(@as(u32, 80), cfg.thresholds.function_lines_max);
    try std.testing.expectEqual(@as(u32, 10), cfg.thresholds.hotspot_touches);
    try std.testing.expectEqual(@as(u8, 60), cfg.thresholds.co_change_min_confidence_pct);
    try std.testing.expectEqual(@as(u32, 3), cfg.thresholds.co_change_min_commits);
    try std.testing.expectEqual(@as(u32, 10), cfg.thresholds.fan_in_high);
}

test "review config user paths follow XDG_CONFIG_HOME and the plan config.json name" {
    const allocator = std.testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();

    try environment.put("XDG_CONFIG_HOME", "/tmp/xdg-root");
    const config_path = try config.configPathAlloc(allocator, &environment, "config.json");
    defer allocator.free(config_path);
    try std.testing.expectEqualStrings("/tmp/xdg-root/matcha/config.json", config_path);
    const loop_path = try config.configPathAlloc(allocator, &environment, "loop.json");
    defer allocator.free(loop_path);
    try std.testing.expectEqualStrings("/tmp/xdg-root/matcha/loop.json", loop_path);

    try environment.put("XDG_CONFIG_HOME", "relative-root");
    const relative_path = try config.configPathAlloc(allocator, &environment, "config.json");
    defer allocator.free(relative_path);
    try std.testing.expect(std.mem.indexOf(u8, relative_path, "relative-root") == null);
    try std.testing.expect(std.mem.endsWith(u8, relative_path, "/.config/matcha/config.json"));
}

test "review config defaults apply when no config paths are supplied" {
    const allocator = std.testing.allocator;
    var diag: std.Io.Writer.Allocating = .init(allocator);
    defer diag.deinit();

    var resolved = try config.resolve(allocator, std.testing.io, null, null, &diag.writer);
    defer resolved.deinit();

    try expectDefaults(resolved.config);
    try std.testing.expectEqual(@as(usize, 0), diag.written().len);
}

test "review config defaults apply when config files are missing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const user_path = try joinAlloc(allocator, root, "missing-user.json");
    defer allocator.free(user_path);
    const project_path = try joinAlloc(allocator, root, "missing-project.json");
    defer allocator.free(project_path);

    var diag: std.Io.Writer.Allocating = .init(allocator);
    defer diag.deinit();

    var resolved = try config.resolve(allocator, io, user_path, project_path, &diag.writer);
    defer resolved.deinit();

    try expectDefaults(resolved.config);
    try std.testing.expectEqual(@as(usize, 0), diag.written().len);
}

test "review config merges project overrides over user overrides over defaults" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const user_path = try joinAlloc(allocator, root, "user.json");
    defer allocator.free(user_path);
    const project_path = try joinAlloc(allocator, root, ".matcha.json");
    defer allocator.free(project_path);

    try writeJson(&tmp, "user.json",
        \\{
        \\  "schema_version": 1,
        \\  "loop": { "backend": "codex" },
        \\  "review": {
        \\    "auto": true,
        \\    "history": { "days": 30 },
        \\    "thresholds": { "cyclomatic_delta": 9, "fan_in_high": 20 }
        \\  }
        \\}
    );
    try writeJson(&tmp, ".matcha.json",
        \\{
        \\  "schema_version": 1,
        \\  "loop": {},
        \\  "review": {
        \\    "auto": false,
        \\    "history": { "max_commits": 150 },
        \\    "thresholds": { "nesting_min": 6 }
        \\  }
        \\}
    );

    var diag: std.Io.Writer.Allocating = .init(allocator);
    defer diag.deinit();

    var resolved = try config.resolve(allocator, io, user_path, project_path, &diag.writer);
    defer resolved.deinit();

    try std.testing.expectEqual(false, resolved.config.auto);
    try std.testing.expectEqual(@as(u32, 30), resolved.config.history.days);
    try std.testing.expectEqual(@as(u32, 150), resolved.config.history.max_commits);
    try std.testing.expectEqual(@as(u32, 9), resolved.config.thresholds.cyclomatic_delta);
    try std.testing.expectEqual(@as(u32, 20), resolved.config.thresholds.fan_in_high);
    try std.testing.expectEqual(@as(u32, 6), resolved.config.thresholds.nesting_min);
    try std.testing.expectEqual(@as(u32, 15), resolved.config.thresholds.cyclomatic_max);
    try std.testing.expectEqual(@as(u32, 80), resolved.config.thresholds.function_lines_max);
    try std.testing.expectEqual(@as(u32, 10), resolved.config.thresholds.hotspot_touches);
    try std.testing.expectEqual(@as(u8, 60), resolved.config.thresholds.co_change_min_confidence_pct);
    try std.testing.expectEqual(@as(u32, 3), resolved.config.thresholds.co_change_min_commits);
    try std.testing.expectEqual(@as(usize, 0), diag.written().len);
}

test "review config accepts a project file holding only the review object" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const project_path = try joinAlloc(allocator, root, ".matcha.json");
    defer allocator.free(project_path);

    try writeJson(&tmp, ".matcha.json",
        \\{
        \\  "review": {
        \\    "auto": true,
        \\    "thresholds": { "hotspot_touches": 3 }
        \\  }
        \\}
    );

    var diag: std.Io.Writer.Allocating = .init(allocator);
    defer diag.deinit();

    var resolved = try config.resolve(allocator, io, null, project_path, &diag.writer);
    defer resolved.deinit();

    try std.testing.expect(resolved.config.auto);
    try std.testing.expectEqual(@as(u32, 3), resolved.config.thresholds.hotspot_touches);
    try std.testing.expectEqual(@as(u32, 365), resolved.config.history.days);
    try std.testing.expectEqual(@as(u32, 2000), resolved.config.history.max_commits);
    try std.testing.expectEqual(@as(u32, 5), resolved.config.thresholds.cyclomatic_delta);
}

test "review config ignores unrelated top-level keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const user_path = try joinAlloc(allocator, root, "user.json");
    defer allocator.free(user_path);

    try writeJson(&tmp, "user.json",
        \\{
        \\  "schema_version": 1,
        \\  "backend": "codex",
        \\  "etiquette": { "reminder_every": 4 },
        \\  "review": { "history": { "days": 90 } }
        \\}
    );

    var diag: std.Io.Writer.Allocating = .init(allocator);
    defer diag.deinit();

    var resolved = try config.resolve(allocator, io, user_path, null, &diag.writer);
    defer resolved.deinit();

    try std.testing.expectEqual(@as(u32, 90), resolved.config.history.days);
    try std.testing.expectEqual(false, resolved.config.auto);
    try std.testing.expectEqual(@as(usize, 0), diag.written().len);
}

test "review config rejects invalid bounds and wrong types" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const project_path = try joinAlloc(allocator, root, ".matcha.json");
    defer allocator.free(project_path);

    const cases = [_][]const u8{
        "{\"review\":{\"history\":{\"days\":0}}}",
        "{\"review\":{\"history\":{\"max_commits\":0}}}",
        "{\"review\":{\"thresholds\":{\"co_change_min_confidence_pct\":150}}}",
        "{\"review\":{\"thresholds\":{\"co_change_min_confidence_pct\":-1}}}",
        "{\"review\":{\"history\":{\"days\":\"30\"}}}",
        "{\"review\":{\"auto\":\"yes\"}}",
        "{\"review\":{\"thresholds\":{\"cyclomatic_delta\":1.5}}}",
        "{\"review\":{\"unknown\":true}}",
        "{\"review\":{\"thresholds\":{\"mispelled\":4}}}",
        "{\"review\":[]}",
        "[]",
        "{\"review\":",
    };
    for (cases) |body| {
        try writeJson(&tmp, ".matcha.json", body);
        var diag: std.Io.Writer.Allocating = .init(allocator);
        defer diag.deinit();
        try std.testing.expectError(
            error.InvalidReviewConfig,
            config.resolve(allocator, io, null, project_path, &diag.writer),
        );
        try std.testing.expect(diag.written().len > 0);
    }
}

test "review config diagnostics name the offending field" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const project_path = try joinAlloc(allocator, root, ".matcha.json");
    defer allocator.free(project_path);

    try writeJson(&tmp, ".matcha.json", "{\"review\":{\"history\":{\"days\":0}}}");
    var diag: std.Io.Writer.Allocating = .init(allocator);
    defer diag.deinit();
    try std.testing.expectError(
        error.InvalidReviewConfig,
        config.resolve(allocator, io, null, project_path, &diag.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, diag.written(), "review.history.days") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.written(), project_path) != null);
}
