const std = @import("std");

pub const directory_name = "etiquette";

pub const default_reminder_every: u32 = 5;

pub const reminder_sentence =
    "Continue following all project rules in etiquette/ for this session.";

pub const Delivery = enum { startup, reminder, none };

pub fn deliveryFor(prior_submissions: u32, reminder_every: u32) Delivery {
    const every = if (reminder_every == 0) default_reminder_every else reminder_every;
    std.debug.assert(every > 0);
    const delivery: Delivery = if (prior_submissions == 0)
        .startup
    else if (prior_submissions % every == 0)
        .reminder
    else
        .none;
    std.debug.assert((prior_submissions == 0) == (delivery == .startup));
    std.debug.assert((delivery == .reminder) ==
        (prior_submissions > 0 and prior_submissions % every == 0));
    return delivery;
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
    std.debug.assert(agent_cwd.len > 0);
    std.debug.assert(agent_cwd.len <= std.math.maxInt(u32));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const directory = try std.fs.path.join(a, &.{ agent_cwd, directory_name });
    std.debug.assert(directory.len > agent_cwd.len);
    std.debug.assert(std.mem.startsWith(u8, directory, agent_cwd));
    var dir = openDirectory(io, directory) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => {
            report(
                diagnostics,
                "Project etiquette: cannot open {s}: {s}\n",
                .{ directory, @errorName(err) },
            );
            return null;
        },
    };
    defer dir.close(io);

    var scan = try collectCandidates(a, io, &dir, directory, diagnostics);
    std.mem.sort(Candidate, scan.candidates.items, {}, candidateLessThan);
    std.debug.assert(scan.candidates.items.len <= max_inline_files);

    const oversized = try readCandidates(a, io, &dir, directory, &scan, diagnostics);
    const has_content = hasContent(scan.candidates.items);

    if (scan.unreadable_paths.items.len > 0 or oversized or scan.enumeration_failed) {
        std.debug.assert(directory.len > 0);
        std.debug.assert(scan.unreadable_paths.items.len <=
            max_scanned_entries + max_inline_files);
        return readAllInstruction(
            allocator,
            a,
            directory,
            scan.unreadable_paths.items,
            oversized,
        ) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.WriteFailed => error.OutOfMemory,
        };
    }
    if (!has_content) return null;
    return inlineBlock(allocator, a, scan.candidates.items) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.OutOfMemory,
    };
}

const Scan = struct {
    candidates: std.ArrayList(Candidate) = .empty,
    unreadable_paths: std.ArrayList([]const u8) = .empty,
    too_many: bool = false,
    enumeration_failed: bool = false,
};

fn collectCandidates(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: *std.Io.Dir,
    directory: []const u8,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!Scan {
    std.debug.assert(directory.len > 0);
    std.debug.assert(directory.len <= std.math.maxInt(u32));
    var scan: Scan = .{};
    var scanned: usize = 0;
    var iterator = dir.iterate();
    while (true) {
        const entry = iterator.next(io) catch |err| {
            scan.enumeration_failed = true;
            report(
                diagnostics,
                "Project etiquette: cannot list {s}: {s}\n",
                .{ directory, @errorName(err) },
            );
            break;
        } orelse break;
        scanned += 1;
        if (scanned > max_scanned_entries) {
            scan.too_many = true;
            break;
        }
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;

        const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                try appendUnreadable(arena, &scan, directory, entry.name, err, diagnostics);
                continue;
            },
        };
        if (stat.kind != .file) continue;
        if (scan.candidates.items.len >= max_inline_files) {
            scan.too_many = true;
            continue;
        }
        try scan.candidates.append(arena, .{
            .name = try arena.dupe(u8, entry.name),
            .size = stat.size,
        });
    }
    return scan;
}

fn appendUnreadable(
    arena: std.mem.Allocator,
    scan: *Scan,
    directory: []const u8,
    name: []const u8,
    err: anyerror,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(directory.len > 0);
    std.debug.assert(scan.candidates.items.len <= max_scanned_entries + max_inline_files);
    const owned = try arena.dupe(u8, name);
    try scan.candidates.append(arena, .{ .name = owned, .size = 0, .unreadable = true });
    try scan.unreadable_paths.append(
        arena,
        try std.fs.path.join(arena, &.{ directory, owned }),
    );
    report(
        diagnostics,
        "Project etiquette: cannot inspect {s}{c}{s}: {s}\n",
        .{ directory, std.Io.Dir.path.sep, owned, @errorName(err) },
    );
}

fn readCandidates(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: *std.Io.Dir,
    directory: []const u8,
    scan: *Scan,
    diagnostics: ?*std.Io.Writer,
) std.mem.Allocator.Error!bool {
    std.debug.assert(directory.len > 0);
    std.debug.assert(scan.candidates.items.len <= max_inline_files);
    var total_bytes: u64 = 0;
    var oversized = scan.too_many;
    for (scan.candidates.items) |*candidate| {
        if (candidate.unreadable) continue;
        std.debug.assert(total_bytes <= max_inline_bytes);
        if (candidate.size > max_inline_bytes - total_bytes) {
            oversized = true;
            continue;
        }
        const full_path = try std.fs.path.join(arena, &.{ directory, candidate.name });
        const bytes = dir.readFileAlloc(
            io,
            candidate.name,
            arena,
            .limited(candidate.size + 1),
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.StreamTooLong) {
                oversized = true;
                continue;
            }
            candidate.unreadable = true;
            try scan.unreadable_paths.append(arena, full_path);
            report(
                diagnostics,
                "Project etiquette: cannot read {s}: {s}\n",
                .{ full_path, @errorName(err) },
            );
            continue;
        };
        if (bytes.len > max_inline_bytes - total_bytes) {
            oversized = true;
            continue;
        }
        total_bytes += bytes.len;
        std.debug.assert(total_bytes <= max_inline_bytes);
        if (std.mem.trim(u8, bytes, " \t\r\n\x0b\x0c").len == 0) continue;
        candidate.bytes = bytes;
    }
    return oversized;
}

fn hasContent(candidates: []const Candidate) bool {
    std.debug.assert(candidates.len <= max_inline_files);
    for (candidates) |candidate| {
        if (candidate.bytes != null) return true;
    }
    return false;
}

fn candidateLessThan(_: void, left: Candidate, right: Candidate) bool {
    std.debug.assert(left.name.len <= std.math.maxInt(u32));
    std.debug.assert(right.name.len <= std.math.maxInt(u32));
    std.debug.assert(std.mem.endsWith(u8, left.name, ".md"));
    std.debug.assert(std.mem.endsWith(u8, right.name, ".md"));
    return std.mem.order(u8, left.name, right.name) == .lt;
}

fn openDirectory(io: std.Io, directory: []const u8) std.Io.Dir.OpenError!std.Io.Dir {
    std.debug.assert(directory.len > 0);
    if (std.Io.Dir.path.isAbsolute(directory)) {
        std.debug.assert(std.fs.path.isAbsolute(directory));
        return std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true });
    }
    return std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
}

fn inlineBlock(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    candidates: []const Candidate,
) (std.mem.Allocator.Error || std.Io.Writer.Error)![]u8 {
    std.debug.assert(candidates.len <= max_inline_files);
    var output = std.Io.Writer.Allocating.init(arena);
    try output.writer.writeAll(startup_sentence);
    try output.writer.writeAll("\n\n");
    const header_len = output.written().len;
    std.debug.assert(header_len == startup_sentence.len + 2);
    for (candidates) |candidate| {
        const bytes = candidate.bytes orelse continue;
        std.debug.assert(bytes.len <= max_inline_bytes);
        std.debug.assert(candidate.name.len > 0);
        try output.writer.print("## {s}\n\n", .{candidate.name});
        try output.writer.writeAll(bytes);
        if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') try output.writer.writeByte('\n');
        try output.writer.writeByte('\n');
    }
    const written = output.written();
    std.debug.assert(written.len >= header_len);
    return try allocator.dupe(u8, written);
}

fn readAllInstruction(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    directory: []const u8,
    unreadable_paths: []const []const u8,
    oversized: bool,
) (std.mem.Allocator.Error || std.Io.Writer.Error)![]u8 {
    std.debug.assert(directory.len > 0);
    std.debug.assert(unreadable_paths.len <= max_scanned_entries + max_inline_files);
    var output = std.Io.Writer.Allocating.init(arena);
    try output.writer.writeAll("Project etiquette could not be included in this prompt.");
    if (oversized) try output.writer.writeAll(" The rules are too large to inline.");
    try output.writer.print(
        "\n\nBefore doing any work, open and read every immediate .md file in {s} " ++
            "in bytewise filename order and follow all of them throughout this session.\n",
        .{directory},
    );
    if (unreadable_paths.len > 0) {
        try output.writer.writeAll(
            "These eligible files could not be read while preparing this prompt " ++
                "and must be read before work: ",
        );
        for (unreadable_paths, 0..) |path, index| {
            if (index > 0) try output.writer.writeAll(", ");
            try output.writer.writeAll(path);
        }
        try output.writer.writeAll(".\n");
    }
    return try allocator.dupe(u8, output.written());
}

fn report(diagnostics: ?*std.Io.Writer, comptime format: []const u8, args: anytype) void {
    std.debug.assert(format.len > 0);
    const writer = diagnostics orelse return;
    writer.print(format, args) catch return;
    writer.flush() catch {};
}

pub fn testRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    std.debug.assert(tmp.sub_path.len > 0);
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    std.debug.assert(root.len > ".zig-cache/tmp/".len);
    return root;
}
