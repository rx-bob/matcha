const std = @import("std");

pub const directory_name = "etiquette";

pub const default_reminder_every: u32 = 5;

pub const reminder_sentence = "Continue following all project rules in etiquette/ for this session.";

pub const Delivery = enum { startup, reminder, none };

pub fn deliveryFor(prior_submissions: u32, reminder_every: u32) Delivery {
    if (prior_submissions == 0) return .startup;
    const every = if (reminder_every == 0) default_reminder_every else reminder_every;
    if (prior_submissions % every == 0) return .reminder;
    return .none;
}

pub const max_inline_files: usize = 64;

pub const max_inline_bytes: u64 = 64 * 1024;

const max_scanned_entries: usize = 4096;

pub const startup_sentence = "Follow all project etiquette below throughout this session.";

const Candidate = struct {
    name: []const u8,
    size: u64,
    bytes: ?[]const u8 = null,
    unreadable: bool = false,
};

pub fn loadBlock(
    allocator: std.mem.Allocator,
    io: std.Io,
    agent_cwd: []const u8,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const directory = try std.fs.path.join(a, &.{ agent_cwd, directory_name });
    var dir = openDirectory(io, directory) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => {
            report(diagnostics, "Project etiquette: cannot open {s}: {s}\n", .{ directory, @errorName(err) });
            return null;
        },
    };
    defer dir.close(io);

    var candidates: std.ArrayList(Candidate) = .empty;
    var unreadable_paths: std.ArrayList([]const u8) = .empty;
    var scanned: usize = 0;
    var too_many = false;
    var enumeration_failed = false;
    var iterator = dir.iterate();
    while (true) {
        const entry = iterator.next(io) catch |err| {
            enumeration_failed = true;
            report(diagnostics, "Project etiquette: cannot list {s}: {s}\n", .{ directory, @errorName(err) });
            break;
        } orelse break;
        scanned += 1;
        if (scanned > max_scanned_entries) {
            too_many = true;
            break;
        }
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;

        const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                const name = try a.dupe(u8, entry.name);
                try candidates.append(a, .{ .name = name, .size = 0, .unreadable = true });
                try unreadable_paths.append(a, try std.fs.path.join(a, &.{ directory, name }));
                report(diagnostics, "Project etiquette: cannot inspect {s}{c}{s}: {s}\n", .{ directory, std.Io.Dir.path.sep, name, @errorName(err) });
                continue;
            },
        };
        if (stat.kind != .file) continue;
        if (candidates.items.len >= max_inline_files) {
            too_many = true;
            continue;
        }
        try candidates.append(a, .{ .name = try a.dupe(u8, entry.name), .size = stat.size });
    }

    std.mem.sort(Candidate, candidates.items, {}, candidateLessThan);

    var total_bytes: u64 = 0;
    var oversized = too_many;
    for (candidates.items) |*candidate| {
        if (candidate.unreadable) continue;
        if (candidate.size > max_inline_bytes - total_bytes) {
            oversized = true;
            continue;
        }
        const full_path = try std.fs.path.join(a, &.{ directory, candidate.name });
        const bytes = dir.readFileAlloc(io, candidate.name, a, .limited(candidate.size + 1)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.StreamTooLong) {
                oversized = true;
                continue;
            }
            candidate.unreadable = true;
            try unreadable_paths.append(a, full_path);
            report(diagnostics, "Project etiquette: cannot read {s}: {s}\n", .{ full_path, @errorName(err) });
            continue;
        };
        if (bytes.len > max_inline_bytes - total_bytes) {
            oversized = true;
            continue;
        }
        total_bytes += bytes.len;
        if (std.mem.trim(u8, bytes, " \t\r\n\x0b\x0c").len == 0) continue;
        candidate.bytes = bytes;
    }

    var has_content = false;
    for (candidates.items) |candidate| {
        if (candidate.bytes != null) {
            has_content = true;
            break;
        }
    }

    if (unreadable_paths.items.len > 0 or oversized or enumeration_failed) {
        return readAllInstruction(allocator, a, directory, unreadable_paths.items, oversized) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => error.OutOfMemory,
        };
    }
    if (!has_content) return null;
    return inlineBlock(allocator, a, candidates.items) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.OutOfMemory,
    };
}

fn candidateLessThan(_: void, left: Candidate, right: Candidate) bool {
    return std.mem.order(u8, left.name, right.name) == .lt;
}

fn openDirectory(io: std.Io, directory: []const u8) std.Io.Dir.OpenError!std.Io.Dir {
    if (std.Io.Dir.path.isAbsolute(directory))
        return std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true });
    return std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
}

fn inlineBlock(allocator: std.mem.Allocator, arena: std.mem.Allocator, candidates: []const Candidate) (std.mem.Allocator.Error || std.Io.Writer.Error)![]u8 {
    var output = std.Io.Writer.Allocating.init(arena);
    try output.writer.writeAll(startup_sentence);
    try output.writer.writeAll("\n\n");
    for (candidates) |candidate| {
        const bytes = candidate.bytes orelse continue;
        try output.writer.print("## {s}\n\n", .{candidate.name});
        try output.writer.writeAll(bytes);
        if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') try output.writer.writeByte('\n');
        try output.writer.writeByte('\n');
    }
    return try allocator.dupe(u8, output.written());
}

fn readAllInstruction(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    directory: []const u8,
    unreadable_paths: []const []const u8,
    oversized: bool,
) (std.mem.Allocator.Error || std.Io.Writer.Error)![]u8 {
    var output = std.Io.Writer.Allocating.init(arena);
    try output.writer.writeAll("Project etiquette could not be included in this prompt.");
    if (oversized) try output.writer.writeAll(" The rules are too large to inline.");
    try output.writer.print(
        "\n\nBefore doing any work, open and read every immediate .md file in {s} in bytewise filename order and follow all of them throughout this session.\n",
        .{directory},
    );
    if (unreadable_paths.len > 0) {
        try output.writer.writeAll("These eligible files could not be read while preparing this prompt and must be read before work: ");
        for (unreadable_paths, 0..) |path, index| {
            if (index > 0) try output.writer.writeAll(", ");
            try output.writer.writeAll(path);
        }
        try output.writer.writeAll(".\n");
    }
    return try allocator.dupe(u8, output.written());
}

fn report(diagnostics: ?*std.Io.Writer, comptime format: []const u8, args: anytype) void {
    const writer = diagnostics orelse return;
    writer.print(format, args) catch return;
    writer.flush() catch {};
}

pub fn testRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}
