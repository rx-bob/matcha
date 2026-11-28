const std = @import("std");
const form_mod = @import("../../../src/loop/tui/form.zig");
const render = @import("../../../src/loop/tui/render.zig");

test "loop form terminal key decoder handles characters controls and arrow sequences" {
    const cases = [_]struct { bytes: []const u8, expected: form_mod.Key }{
        .{ .bytes = "\x1b[A", .expected = .up },
        .{ .bytes = "\x1b[B", .expected = .down },
        .{ .bytes = "\x1b[C", .expected = .right },
        .{ .bytes = "\x1b[D", .expected = .left },
        .{ .bytes = "\x1b", .expected = .escape },
        .{ .bytes = "\x1b[", .expected = .escape },
        .{ .bytes = "\x03", .expected = .ctrl_c },
        .{ .bytes = "\t", .expected = .tab },
        .{ .bytes = "\x7f", .expected = .backspace },
        .{ .bytes = "\r", .expected = .enter },
        .{ .bytes = "s", .expected = .{ .char = 's' } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, render.decodeKeyBytes(case.bytes));
    }
}

test "loop form frame renders drill-ins and project override badges" {
    const allocator = std.testing.allocator;
    var form = form_mod.FormState.init(.{
        .backend = .codex,
        .prompt = "Continue the work",
        .model = "configured-model",
        .context_mode = .fresh,
    }, .{ .model = true }, .launch);
    defer form.deinit(allocator);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try render.renderFrame(allocator, &form, 80, 28, &output.writer);
    try expectText(output.written(), "Continue the work");
    try expectText(output.written(), "configured-model");
    try expectText(output.written(), "on / codex / configured-model");
    try expectText(output.written(), "[.matcha.json]");
    var lines = std.mem.splitScalar(u8, output.written(), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "Compact Threshold") == null) continue;
        try expectText(line, "\x1b[2m");
        break;
    } else return error.MissingThresholdRow;
    try expectText(output.written(), "Advanced");
    try expectText(output.written(), "Verifier options");

    output.clearRetainingCapacity();
    form.view = .verifier;
    try render.renderFrame(allocator, &form, 80, 20, &output.writer);
    try expectText(output.written(), "matcha loop > Verifier");
    try expectText(output.written(), "Verifier Backend");

    output.clearRetainingCapacity();
    form.view = .advanced;
    form.error_message = "Enter a positive number";
    try render.renderFrame(allocator, &form, 80, 20, &output.writer);
    try expectText(output.written(), "matcha loop > Advanced");
    try expectText(output.written(), "Context Window");
    try expectText(output.written(), "\x1b[31mEnter a positive number");
}

test "loop form fits narrow terminals and protects frame from control characters" {
    const allocator = std.testing.allocator;
    var form = form_mod.FormState.init(.{
        .backend = .codex,
        .prompt = "工作を続ける\n\x1b[2J工作を続ける工作を続ける" ++
            "工作を続ける工作を続ける工作を続ける",
    }, .{ .backend = true }, .launch);
    defer form.deinit(allocator);
    form.cursor = 0;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    for ([_]usize{ 12, 38, 60, 80 }) |width| {
        output.clearRetainingCapacity();
        try render.renderFrame(allocator, &form, width, 8, &output.writer);
        try std.testing.expect(std.unicode.utf8ValidateSlice(output.written()));
        const clears = std.mem.count(u8, output.written(), "\x1b[2J");
        try std.testing.expectEqual(@as(usize, 1), clears);
        var lines = std.mem.splitScalar(u8, output.written(), '\n');
        var rows: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            rows += 1;
            var index: usize = 0;
            var columns: usize = 0;
            while (index < line.len) {
                if (line[index] == 0x1b) {
                    try std.testing.expectEqual(@as(u8, '['), line[index + 1]);
                    index += 2;
                    while (index < line.len and line[index] < 'A') index += 1;
                    index += 1;
                } else {
                    const length = try std.unicode.utf8ByteSequenceLength(line[index]);
                    columns += if (length == 1) @as(usize, 1) else 2;
                    index += length;
                }
            }
            try std.testing.expect(columns < width);
        }
        try std.testing.expect(rows <= 8);
    }
}

test "loop form shows the edit cursor and backspace deletes a whole character" {
    const allocator = std.testing.allocator;
    var form = form_mod.FormState.init(.{ .backend = .codex, .prompt = "éx" }, .{}, .launch);
    defer form.deinit(allocator);
    form.cursor = 0;
    _ = form.handleKey(.enter);
    _ = form.handleKey(.left);
    _ = form.handleKey(.backspace);
    _ = form.handleKey(.{ .char = 'b' });
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try render.renderFrame(allocator, &form, 60, 8, &output.writer);
    try expectText(output.written(), "b\x1b[7mx\x1b[0m");
    _ = form.handleKey(.enter);
    try std.testing.expectEqualStrings("bx", form.run.prompt);
}

fn expectText(output: []const u8, expected: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, output, expected) != null);
}

test "main footer shows arrow glyphs and the escape poll stays at 80ms" {
    const allocator = std.testing.allocator;
    var form = form_mod.FormState.init(
        .{ .backend = .codex, .prompt = "objective" },
        .{},
        .launch,
    );
    defer form.deinit(allocator);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try render.renderFrame(allocator, &form, 100, 28, &output.writer);
    try expectText(
        output.written(),
        "↑/↓ move  ←/→/Enter edit  s save  r/Enter start  Esc cancel",
    );
    try std.testing.expectEqual(@as(c_int, 80), render.escape_poll_ms);
}
