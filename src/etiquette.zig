const std = @import("std");

pub const directory_name = "etiquette";

/// Default number of user submissions between reminders.
pub const default_reminder_every: u32 = 5;

/// One-line reminder appended to a worker continuation.
pub const reminder_sentence = "Continue following all project rules in etiquette/ for this session.";

/// Which etiquette text, if any, belongs on the incoming submission.
pub const Delivery = enum { startup, reminder, none };

/// Decide delivery from the number of submissions already admitted in the
/// session. Zero is the first submission and receives the startup block. After
/// that, a reminder is due on submissions whose prior count is a multiple of
/// the interval: N, 2N, and so on.
pub fn deliveryFor(prior_submissions: u32, reminder_every: u32) Delivery {
    if (prior_submissions == 0) return .startup;
    const every = if (reminder_every == 0) default_reminder_every else reminder_every;
    if (prior_submissions % every == 0) return .reminder;
    return .none;
}

/// Maximum number of Markdown files inlined into a single prompt.
pub const max_inline_files: usize = 64;

/// Maximum total size of Markdown inlined into a single prompt.
pub const max_inline_bytes: u64 = 64 * 1024;

/// Bound on directory entries inspected by one load.
const max_scanned_entries: usize = 4096;

const startup_sentence = "Follow all project etiquette below throughout this session.";

const Candidate = struct {
    name: []const u8,
    size: u64,
    bytes: ?[]const u8 = null,
    unreadable: bool = false,
};

/// Read the project etiquette rules for an explicit agent working directory.
///
/// Returns an owned block of literal prompt text, or null when the directory is
/// absent or holds no eligible Markdown. Only the immediate `etiquette/`
/// directory is read, in bytewise filename order. Read failures are reported to
/// `diagnostics` by path and never include rule text.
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
            // Entry removed or a dangling symlink: no longer an eligible file.
            error.FileNotFound => continue,
            else => {
                const name = try a.dupe(u8, entry.name);
                try candidates.append(a, .{ .name = name, .size = 0, .unreadable = true });
                try unreadable_paths.append(a, try std.fs.path.join(a, &.{ directory, name }));
                report(diagnostics, "Project etiquette: cannot inspect {s}{c}{s}: {s}\n", .{ directory, std.Io.Dir.path.sep, name, @errorName(err) });
                continue;
            },
        };
        // Subdirectories, sockets and other non-regular entries are skipped.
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
                // The file grew after it was inspected; do not inline a partial rule set.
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

fn testRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

test "reads immediate markdown in bytewise filename order and preserves rule text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/20-style.md", .data = "Use two spaces, never tabs.\n" });
    const build_rule = "Build with {{objective}} exactly.\n\n  indented line kept\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = build_rule });
    const root = try testRoot(allocator, &tmp);
    defer allocator.free(root);

    const block = (try loadBlock(allocator, io, root, null)).?;
    defer allocator.free(block);
    const build_index = std.mem.indexOf(u8, block, "10-build.md").?;
    const style_index = std.mem.indexOf(u8, block, "20-style.md").?;
    try std.testing.expect(build_index < style_index);
    try std.testing.expect(std.mem.indexOf(u8, block, build_rule) != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "Use two spaces, never tabs.") != null);
    try std.testing.expect(std.mem.startsWith(u8, block, startup_sentence));
}

test "absent, empty, nested and ineligible directories leave the prompt untouched" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(allocator, &tmp);
    defer allocator.free(root);

    try std.testing.expect((try loadBlock(allocator, io, root, null)) == null);

    try tmp.dir.createDirPath(io, directory_name);
    try std.testing.expect((try loadBlock(allocator, io, root, null)) == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/notes.txt", .data = "ignored" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/code.zig", .data = "ignored" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/blank.md", .data = " \n\t\r\n" });
    try tmp.dir.createDirPath(io, "etiquette/nested.md");
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/nested.md/inside.md", .data = "ignored" });
    try std.testing.expect((try loadBlock(allocator, io, root, null)) == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/30-parent.md", .data = "parent only\n" });
    const parent_block = (try loadBlock(allocator, io, root, null)).?;
    defer allocator.free(parent_block);
    try std.testing.expect(std.mem.indexOf(u8, parent_block, "parent only") != null);

    const subdir = try std.fs.path.join(allocator, &.{ root, "subdir" });
    defer allocator.free(subdir);
    try tmp.dir.createDirPath(io, "subdir");
    try std.testing.expect((try loadBlock(allocator, io, subdir, null)) == null);

    try tmp.dir.createDirPath(io, "subdir/etiquette");
    try tmp.dir.writeFile(io, .{ .sub_path = "subdir/etiquette/10-build.md", .data = "subdir only\n" });
    const block = (try loadBlock(allocator, io, subdir, null)).?;
    defer allocator.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "subdir only") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "parent only") == null);
    try std.testing.expect(std.mem.indexOf(u8, block, "blank") == null);
}

test "symlinked markdown participates in filename order" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, directory_name);
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/target.md", .data = "linked rule body\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "first rule\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/20-style.md", .data = "third rule\n" });
    try tmp.dir.symLink(io, "../rules/target.md", "etiquette/15-linked.md", .{});
    const root = try testRoot(allocator, &tmp);
    defer allocator.free(root);

    const block = (try loadBlock(allocator, io, root, null)).?;
    defer allocator.free(block);
    const first = std.mem.indexOf(u8, block, "10-build.md").?;
    const linked = std.mem.indexOf(u8, block, "15-linked.md").?;
    const last = std.mem.indexOf(u8, block, "20-style.md").?;
    try std.testing.expect(first < linked and linked < last);
    try std.testing.expect(std.mem.indexOf(u8, block, "linked rule body") != null);
}

test "unreadable rule is reported by path and named in the read-before-work instruction" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "readable rule\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/20-secret.md", .data = "private rule text\n" });
    tmp.dir.setFilePermissions(io, "etiquette/20-secret.md", @fromBackingInt(@intCast(0o000)), .{}) catch return error.SkipZigTest;
    defer tmp.dir.setFilePermissions(io, "etiquette/20-secret.md", @fromBackingInt(@intCast(0o644)), .{}) catch {};
    const root = try testRoot(allocator, &tmp);
    defer allocator.free(root);

    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    const block = (try loadBlock(allocator, io, root, &diagnostics.writer)).?;
    defer allocator.free(block);
    const unreadable_path = try std.fs.path.join(allocator, &.{ root, directory_name, "20-secret.md" });
    defer allocator.free(unreadable_path);
    try std.testing.expect(std.mem.indexOf(u8, block, "bytewise filename order") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, unreadable_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "private rule text") == null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), unreadable_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "private rule text") == null);
}

test "oversized rule set produces a bounded read-all instruction" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, directory_name);
    const large = try allocator.alloc(u8, max_inline_bytes + 1);
    defer allocator.free(large);
    @memset(large, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = large });
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/20-style.md", .data = "small rule\n" });
    const root = try testRoot(allocator, &tmp);
    defer allocator.free(root);

    const block = (try loadBlock(allocator, io, root, null)).?;
    defer allocator.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "too large to inline") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "bytewise filename order") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "small rule") == null);
    try std.testing.expect(block.len < 2048);
}

test "delivery follows startup and N, 2N, and interval-one boundaries" {
    const Case = struct {
        prior: u32,
        interval: u32,
        expected: Delivery,
    };
    const cases = [_]Case{
        .{ .prior = 0, .interval = 5, .expected = .startup },
        .{ .prior = 0, .interval = 1, .expected = .startup },
        .{ .prior = 1, .interval = 5, .expected = .none },
        .{ .prior = 4, .interval = 5, .expected = .none },
        .{ .prior = 5, .interval = 5, .expected = .reminder },
        .{ .prior = 9, .interval = 5, .expected = .none },
        .{ .prior = 10, .interval = 5, .expected = .reminder },
        .{ .prior = 1, .interval = 2, .expected = .none },
        .{ .prior = 2, .interval = 2, .expected = .reminder },
        .{ .prior = 3, .interval = 2, .expected = .none },
        .{ .prior = 4, .interval = 2, .expected = .reminder },
        .{ .prior = 1, .interval = 1, .expected = .reminder },
        .{ .prior = 2, .interval = 1, .expected = .reminder },
        .{ .prior = 0, .interval = 0, .expected = .startup },
        .{ .prior = 5, .interval = 0, .expected = .reminder },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, deliveryFor(case.prior, case.interval));
    }
}

test "loading rules releases allocations at every OOM point" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });
    const root = try testRoot(allocator, &tmp);
    defer allocator.free(root);

    var saw_success = false;
    for (0..48) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (loadBlock(failing.allocator(), io, root, null)) |maybe_block| {
            if (maybe_block) |block| failing.allocator().free(block);
            saw_success = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_success and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_success);
}
