const std = @import("std");

pub const ScanWarning = struct {
    rel_path: []const u8,
    reason: []const u8,
};

pub fn takeTwoSlices(
    allocator: std.mem.Allocator,
    first: anytype,
    second: anytype,
    free_first: anytype,
) error{OutOfMemory}!@TypeOf(.{
    .first = first.items,
    .second = second.items,
}) {
    std.debug.assert(first.items.len <= std.math.maxInt(u32));
    std.debug.assert(second.items.len <= std.math.maxInt(u32));
    const first_slice = first.toOwnedSlice(allocator) catch return error.OutOfMemory;
    errdefer free_first(allocator, first_slice);

    const second_slice = second.toOwnedSlice(allocator) catch return error.OutOfMemory;
    std.debug.assert(first_slice.len <= std.math.maxInt(u32));
    std.debug.assert(second_slice.len <= std.math.maxInt(u32));
    return .{ .first = first_slice, .second = second_slice };
}

pub fn duplicateWarnings(
    allocator: std.mem.Allocator,
    warnings: []const ScanWarning,
) ![]ScanWarning {
    const owned = try allocator.alloc(ScanWarning, warnings.len);
    std.debug.assert(owned.len == warnings.len);
    var count: usize = 0;
    errdefer {
        for (owned[0..count]) |warning| {
            allocator.free(warning.rel_path);
            allocator.free(warning.reason);
        }
        allocator.free(owned);
    }

    std.debug.assert(warnings.len <= std.math.maxInt(u32));
    for (warnings) |warning| {
        std.debug.assert(count < owned.len);
        const rel_path = try allocator.dupe(u8, warning.rel_path);
        const reason = allocator.dupe(u8, warning.reason) catch |err| {
            allocator.free(rel_path);
            return err;
        };
        owned[count] = .{ .rel_path = rel_path, .reason = reason };
        count += 1;
    }
    std.debug.assert(count == warnings.len);
    return owned;
}

pub fn freeWarnings(allocator: std.mem.Allocator, warnings: []ScanWarning) void {
    std.debug.assert(warnings.len <= std.math.maxInt(u32));
    for (warnings) |warning| {
        std.debug.assert(warning.rel_path.len <= std.math.maxInt(u32));
        allocator.free(warning.rel_path);
        allocator.free(warning.reason);
    }
    allocator.free(warnings);
}

pub fn freeBytes(allocator: std.mem.Allocator, values: []u8) void {
    std.debug.assert(values.len <= std.math.maxInt(u32));
    allocator.free(values);
}
