const std = @import("std");
const store = @import("loop_store.zig");

pub fn render(allocator: std.mem.Allocator, state: store.LoopState, history: []const u8) ![]u8 {
    std.debug.assert(state.id.len > 0);
    var selected: ?[]u8 = null;
    defer if (selected) |value| allocator.free(value);
    var lines = std.mem.tokenizeScalar(u8, history, '\n');
    while (lines.next()) |line| {
        var parsed = std.json.parseFromSlice(
            store.TurnRecord,
            allocator,
            line,
            .{ .ignore_unknown_fields = true },
        ) catch continue;
        defer parsed.deinit();
        const record = parsed.value;
        if (record.role != .worker or
            record.outcome == .@"error" or
            std.mem.trim(u8, record.summary, " \t\r\n").len == 0)
        {
            continue;
        }
        const copy = try allocator.dupe(u8, record.summary);
        if (selected) |previous| allocator.free(previous);
        selected = copy;
    }
    std.debug.assert(selected == null or selected.?.len > 0);
    const report = selected orelse
        state.completion_summary orelse
        state.last_blocker_summary orelse
        "No work summary was recorded before the loop stopped.";
    return brief(allocator, report);
}

pub fn brief(allocator: std.mem.Allocator, report: []const u8) ![]u8 {
    std.debug.assert(report.len > 0);
    const byte_limit: usize = 800;
    const ellipsis = "…";
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var words = std.mem.tokenizeAny(u8, report, " \t\r\n");
    var count: usize = 0;
    while (words.next()) |word| {
        if (count == 80 or output.items.len + word.len > byte_limit) {
            try output.appendSlice(allocator, ellipsis);
            break;
        }
        if (count > 0) try output.append(allocator, ' ');
        for (word) |byte| try output.append(allocator, if (byte < 32 or byte == 127) ' ' else byte);
        count += 1;
    }
    std.debug.assert(count <= 80);
    std.debug.assert(output.items.len <= byte_limit + ellipsis.len);
    const length = output.items.len;
    const result = try output.toOwnedSlice(allocator);
    std.debug.assert(result.len == length);
    return result;
}
