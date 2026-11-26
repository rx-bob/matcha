const std = @import("std");
const subject = @import("../../src/serve/scan_ownership.zig");
const ScanWarning = subject.ScanWarning;
const duplicateWarnings = subject.duplicateWarnings;
const freeBytes = subject.freeBytes;
const freeWarnings = subject.freeWarnings;
const takeTwoSlices = subject.takeTwoSlices;

fn exerciseTransfer(failing: *std.testing.FailingAllocator) !bool {
    const allocator = failing.allocator();
    var first: std.ArrayList(u8) = .empty;
    var second: std.ArrayList(u8) = .empty;
    defer first.deinit(allocator);
    defer second.deinit(allocator);

    try first.ensureTotalCapacity(allocator, 4);
    try second.ensureTotalCapacity(allocator, 4);
    first.appendAssumeCapacity(1);
    second.appendAssumeCapacity(2);

    const result = takeTwoSlices(allocator, &first, &second, freeBytes) catch {
        return first.items.len == 0 and second.items.len != 0;
    };
    defer allocator.free(result.first);
    defer allocator.free(result.second);
    return false;
}

test "second slice transfer failure frees the first transferred slice" {
    var saw_second_transfer_failure = false;
    for (0..8) |fail_index| {
        for (0..4) |resize_fail_index| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
                .fail_index = fail_index,
                .resize_fail_index = resize_fail_index,
            });
            saw_second_transfer_failure =
                (exerciseTransfer(&failing) catch false) or saw_second_transfer_failure;
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    try std.testing.expect(saw_second_transfer_failure);
}

test "warning duplication frees partial copies on allocation failure" {
    const source = [_]ScanWarning{
        .{ .rel_path = "one.html", .reason = "bad json" },
        .{ .rel_path = "two.html", .reason = "missing tag" },
    };
    var induced_failures: usize = 0;
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        if (duplicateWarnings(failing.allocator(), &source)) |warnings| {
            freeWarnings(failing.allocator(), warnings);
        } else |_| {}
        if (failing.has_induced_failure) induced_failures += 1;
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    try std.testing.expect(induced_failures > 0);
}
