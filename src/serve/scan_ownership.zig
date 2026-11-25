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
) error{OutOfMemory}!@TypeOf(.{ .first = first.items, .second = second.items }) {
    const first_slice = first.toOwnedSlice(allocator) catch return error.OutOfMemory;
    errdefer free_first(allocator, first_slice);

    const second_slice = second.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{ .first = first_slice, .second = second_slice };
}

pub fn duplicateWarnings(allocator: std.mem.Allocator, warnings: []const ScanWarning) ![]ScanWarning {
    const owned = try allocator.alloc(ScanWarning, warnings.len);
    var count: usize = 0;
    errdefer {
        for (owned[0..count]) |warning| {
            allocator.free(warning.rel_path);
            allocator.free(warning.reason);
        }
        allocator.free(owned);
    }

    for (warnings) |warning| {
        const rel_path = try allocator.dupe(u8, warning.rel_path);
        const reason = allocator.dupe(u8, warning.reason) catch |err| {
            allocator.free(rel_path);
            return err;
        };
        owned[count] = .{ .rel_path = rel_path, .reason = reason };
        count += 1;
    }
    return owned;
}

pub fn freeWarnings(allocator: std.mem.Allocator, warnings: []ScanWarning) void {
    for (warnings) |warning| {
        allocator.free(warning.rel_path);
        allocator.free(warning.reason);
    }
    allocator.free(warnings);
}

pub fn freeBytes(allocator: std.mem.Allocator, values: []u8) void {
    allocator.free(values);
}
