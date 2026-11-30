const std = @import("std");
const runner = @import("review_runner.zig");

pub const Progress = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    tty: bool,
    mutex: std.Io.Mutex = .init,
    failed: bool = false,

    pub fn callback(context: ?*anyopaque, event: runner.ProgressEvent) void {
        const self: *Progress = @ptrCast(@alignCast(context.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const text = formatEvent(self.allocator, event, self.tty) catch {
            self.failed = true;
            return;
        };
        defer self.allocator.free(text);
        self.writer.writeAll(text) catch {
            self.failed = true;
            return;
        };
        self.writer.flush() catch {
            self.failed = true;
        };
    }
};

pub fn formatEvent(allocator: std.mem.Allocator, event: runner.ProgressEvent, tty: bool) ![]u8 {
    const status: []const u8 = switch (event.status) {
        .started => "running",
        .completed => "done",
        .failed => "failed",
        .skipped => "skipped",
    };
    const marker = if (tty) "\r" else "";
    return switch (event.status) {
        .started => std.fmt.allocPrint(allocator, "{s}[{s}] {s} ({s})…\n", .{ marker, event.persona_name, status, event.model }),
        .completed => std.fmt.allocPrint(allocator, "{s}[{s}] {s} ({s}, {d}ms, {d} findings)\n", .{ marker, event.persona_name, status, event.model, event.elapsed_ms, event.findings }),
        .failed, .skipped => std.fmt.allocPrint(allocator, "{s}[{s}] {s} ({s})\n", .{ marker, event.persona_name, status, event.model }),
    };
}
