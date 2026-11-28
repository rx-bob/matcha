const std = @import("std");
const subject = @import("../../src/loop/loop_log.zig");
const Pair = subject.Pair;
const open = subject.open;
const openWithFault = subject.openWithFault;

test "logger creates fresh paired files and sequenced JSONL lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/logs",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(dir);
    var pair = try open(std.testing.allocator, std.testing.io, dir, "loop-1");
    defer pair.deinit(std.testing.allocator, std.testing.io);
    try pair.record(std.testing.allocator, std.testing.io, "loop-1", "start", "initial");
    try pair.sync(std.testing.io, .final_sync);
    try std.testing.expectEqual(@as(u64, 1), pair.sequence);
    const first_id = try std.testing.allocator.dupe(u8, pair.invocation_id);
    defer std.testing.allocator.free(first_id);
    const jsonl_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/{s}.jsonl",
        .{ dir, first_id },
    );
    defer std.testing.allocator.free(jsonl_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        jsonl_path,
        std.testing.allocator,
        .unlimited,
    );
    defer std.testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        std.mem.trimEnd(u8, bytes, "\n"),
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("loop-1", parsed.value.object.get("loop_id").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("sequence").?.integer);
    var second = try open(std.testing.allocator, std.testing.io, dir, "loop-1");
    defer second.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(!std.mem.eql(u8, first_id, second.invocation_id));
}

test "audit fault hook covers both opens, both streams, turn and final sync" {
    const TestFault = struct {
        phase: Pair.FaultPhase,
        fn check(context: *anyopaque, phase: Pair.FaultPhase) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.phase == phase) return error.InjectedAuditFailure;
        }
        fn hook(self: *@This()) Pair.Fault {
            return .{ .context = self, .check = check };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/logs",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(dir);
    for ([_]Pair.FaultPhase{ .first_open, .second_open }) |phase| {
        var fault = TestFault{ .phase = phase };
        try std.testing.expectError(
            error.InjectedAuditFailure,
            openWithFault(std.testing.allocator, std.testing.io, dir, "fault-open", fault.hook()),
        );
    }
    for ([_]Pair.FaultPhase{
        .stdout_write,
        .stderr_write,
        .record_write,
        .turn_sync,
        .final_sync,
    }) |phase| {
        var fault = TestFault{ .phase = phase };
        var pair = try openWithFault(
            std.testing.allocator,
            std.testing.io,
            dir,
            "fault-write",
            fault.hook(),
        );
        defer pair.deinit(std.testing.allocator, std.testing.io);
        const result = switch (phase) {
            .stdout_write => pair.raw(
                std.testing.allocator,
                std.testing.io,
                "fault-write",
                "stdout",
                "out",
            ),
            .stderr_write => pair.raw(
                std.testing.allocator,
                std.testing.io,
                "fault-write",
                "stderr",
                "err",
            ),
            .record_write => pair.record(
                std.testing.allocator,
                std.testing.io,
                "fault-write",
                "status",
                "active",
            ),
            .turn_sync, .final_sync => pair.sync(std.testing.io, phase),
            else => unreachable,
        };
        try std.testing.expectError(error.AuditLogFailure, result);
        try std.testing.expectEqual(error.InjectedAuditFailure, pair.failure.?.cause);
    }
}
