const std = @import("std");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const signals_schema = @import("schema.zig");
const scorer = @import("scorer.zig");

pub const max_patch_bytes: usize = review_schema.max_raw_patch_bytes;
pub const max_path_bytes: usize = 1024;
pub const marker_probe_lines: u32 = 20;
pub const max_entries_per_file: usize = 256;
pub const max_hunk_ranges: usize = review_schema.max_records;
pub const truncated_kind: []const u8 = "truncated";
pub const deleted_test_kind: []const u8 = "test-file-deleted";
pub const deleted_test_reason: []const u8 = "test file deleted";

pub const HunkRange = struct {
    path: []const u8,
    oldStart: u32,
    oldCount: u32,
    newStart: u32,
    newCount: u32,
};

pub const FileAnalysis = struct {
    path: []const u8,
    noiseKind: ?signals_schema.NoiseKind = null,
    highRiskPathCategory: ?signals_schema.HighRiskPathKind = null,
    hasMatchingTestChange: ?bool = null,
    escapeHatches: []const scorer.EscapeHatch = &.{},
    weakenedTests: []const scorer.WeakenedTest = &.{},
};

pub const HeuristicsResult = struct {
    files: []const FileAnalysis = &.{},

    pub fn deinit(self: *HeuristicsResult, allocator: std.mem.Allocator) void {
        for (self.files) |file| {
            std.debug.assert(file.path.len > 0);
            if (file.escapeHatches.len > 0) allocator.free(file.escapeHatches);
            if (file.weakenedTests.len > 0) allocator.free(file.weakenedTests);
        }
        if (self.files.len > 0) allocator.free(self.files);
        self.files = &.{};
    }
};

pub const PatchAnalysis = struct {
    files: []const FileAnalysis = &.{},
    hunk_ranges: []const HunkRange = &.{},

    pub fn deinit(self: *PatchAnalysis, allocator: std.mem.Allocator) void {
        for (self.files) |file| {
            std.debug.assert(file.path.len > 0);
            if (file.escapeHatches.len > 0) allocator.free(file.escapeHatches);
            if (file.weakenedTests.len > 0) allocator.free(file.weakenedTests);
        }
        if (self.files.len > 0) allocator.free(self.files);
        if (self.hunk_ranges.len > 0) allocator.free(self.hunk_ranges);
        self.files = &.{};
        self.hunk_ranges = &.{};
    }
};

pub fn analyze(allocator: std.mem.Allocator, document: review_git.DiffDocument) !HeuristicsResult {
    var analysis = try analyzePatch(allocator, document);
    const files = analysis.files;
    analysis.files = &.{};
    analysis.deinit(allocator);
    return .{ .files = files };
}

pub fn hunkRangesAlloc(
    allocator: std.mem.Allocator,
    document: review_git.DiffDocument,
) std.mem.Allocator.Error![]const HunkRange {
    var analysis = try analyzePatch(allocator, document);
    const hunk_ranges = analysis.hunk_ranges;
    analysis.hunk_ranges = &.{};
    analysis.deinit(allocator);
    return hunk_ranges;
}

pub fn analyzePatch(allocator: std.mem.Allocator, document: review_git.DiffDocument) !PatchAnalysis {
    std.debug.assert(document.files.len <= std.math.maxInt(u32));
    if (document.files.len == 0) return .{};

    var path_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer path_index.deinit(allocator);
    try indexPaths(allocator, &path_index, document.files);

    const scans = try allocator.alloc(FileScan, document.files.len);
    defer allocator.free(scans);
    @memset(scans, FileScan{});
    defer freeScanLists(allocator, scans);

    var scan: Scan = .{
        .allocator = allocator,
        .patch = boundedPatch(document.rawPatch),
        .path_index = &path_index,
        .files = document.files,
        .scans = scans,
    };
    defer scan.deinit();
    try scan.run();

    const files = try finalize(allocator, document, &path_index, scans);
    errdefer {
        for (files) |file| {
            if (file.escapeHatches.len > 0) allocator.free(file.escapeHatches);
            if (file.weakenedTests.len > 0) allocator.free(file.weakenedTests);
        }
        allocator.free(files);
    }
    const hunk_ranges = try scan.hunk_ranges.toOwnedSlice(allocator);
    return .{ .files = files, .hunk_ranges = hunk_ranges };
}

fn boundedPatch(patch: []const u8) []const u8 {
    if (patch.len > max_patch_bytes) return patch[0..max_patch_bytes];
    return patch;
}

fn indexPaths(
    allocator: std.mem.Allocator,
    index: *std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
) std.mem.Allocator.Error!void {
    for (files, 0..) |file, position| {
        std.debug.assert(position <= std.math.maxInt(u32));
        if (file.newPath.len > 0) try index.put(allocator, file.newPath, @intCast(position));
        if (file.oldPath.len > 0) try index.put(allocator, file.oldPath, @intCast(position));
    }
}

fn diffPath(file: review_git.DiffFileSummary) []const u8 {
    if (file.newPath.len > 0) return file.newPath;
    return file.oldPath;
}

fn freeScanLists(allocator: std.mem.Allocator, scans: []FileScan) void {
    for (scans) |*scan| {
        scan.escapes.deinit(allocator);
        scan.weakened.deinit(allocator);
    }
}

fn finalize(
    allocator: std.mem.Allocator,
    document: review_git.DiffDocument,
    path_index: *const std.StringHashMapUnmanaged(u32),
    scans: []FileScan,
) ![]const FileAnalysis {
    std.debug.assert(document.files.len == scans.len);
    const files = try allocator.alloc(FileAnalysis, document.files.len);
    var initialized: usize = 0;
    errdefer {
        freeAnalysis(allocator, files[0..initialized]);
        allocator.free(files);
    }

    for (document.files, 0..) |file, position| {
        const path = diffPath(file);
        std.debug.assert(path.len > 0);
        const scan = &scans[position];
        const noise_kind = classifyNoise(file, scan);
        const is_test_file = isTestPath(path);

        files[position] = .{ .path = path };
        initialized += 1;
        files[position].noiseKind = noise_kind;
        files[position].highRiskPathCategory = classifyHighRiskPath(path);

        if (noise_kind == null and !is_test_file and needsTestPairing(file) and isCodePath(path)) {
            files[position].hasMatchingTestChange =
                matchingTestTouched(path_index, document.files, path);
        }
        if (noise_kind == null and !is_test_file) {
            files[position].escapeHatches = try collectEscapeHatches(allocator, scan);
        }
        if (noise_kind == null and is_test_file) {
            if (file.status == .deleted) {
                files[position].weakenedTests = try deletedTestWeakenedAlloc(allocator);
            } else {
                files[position].weakenedTests = try collectWeakenedTests(allocator, scan);
            }
        }
    }
    return files;
}

fn freeAnalysis(allocator: std.mem.Allocator, files: []const FileAnalysis) void {
    for (files) |file| {
        if (file.escapeHatches.len > 0) allocator.free(file.escapeHatches);
        if (file.weakenedTests.len > 0) allocator.free(file.weakenedTests);
    }
}

fn deletedTestWeakenedAlloc(
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error![]const scorer.WeakenedTest {
    const entries = try allocator.alloc(scorer.WeakenedTest, 1);
    entries[0] = .{ .line = 1, .kind = deleted_test_kind, .reason = deleted_test_reason };
    return entries;
}

const EscapeEntry = struct {
    line: u32,
    kind: []const u8,
};

const WeakenedEntry = struct {
    line: u32,
    kind: []const u8,
    reason: []const u8,
};

const FileScan = struct {
    hunk_count: u32 = 0,
    formatting_only: bool = true,
    generated_marker: bool = false,
    escape_truncated: bool = false,
    weakened_truncated: bool = false,
    escapes: std.ArrayListUnmanaged(EscapeEntry) = .empty,
    weakened: std.ArrayListUnmanaged(WeakenedEntry) = .empty,
};

const HunkHeader = struct {
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
};

const Range = struct {
    start: u32,
    count: u32,
};

const BlockState = struct {
    in_block: bool = false,
    in_hunk: bool = false,
    file_index: ?u32 = null,
    is_test: bool = false,
    old_path: []const u8 = "",
    new_path: []const u8 = "",
    old_line: u32 = 0,
    new_line: u32 = 0,
    new_start: u32 = 0,
    removed_assertions: u32 = 0,
    added_assertions: u32 = 0,
    stripped_overflow: bool = false,
};

const Scan = struct {
    allocator: std.mem.Allocator,
    patch: []const u8,
    path_index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    scans: []FileScan,
    old_path_buffer: [max_path_bytes]u8 = undefined,
    new_path_buffer: [max_path_bytes]u8 = undefined,
    removed: std.ArrayList([]const u8) = .empty,
    added: std.ArrayList([]const u8) = .empty,
    hunk_ranges: std.ArrayList(HunkRange) = .empty,
    state: BlockState = .{},

    fn deinit(self: *Scan) void {
        self.removed.deinit(self.allocator);
        self.added.deinit(self.allocator);
        self.hunk_ranges.deinit(self.allocator);
        self.* = undefined;
    }

    fn run(self: *Scan) !void {
        std.debug.assert(self.patch.len <= max_patch_bytes);
        var lines = std.mem.splitScalar(u8, self.patch, '\n');
        var budget: usize = self.patch.len + 1;
        while (lines.next()) |raw_line| {
            if (budget == 0) return;
            budget -= 1;
            const line = trimCarriageReturn(raw_line);
            if (std.mem.startsWith(u8, line, "diff --git ")) {
                try self.finishHunk();
                self.state = .{ .in_block = true };
                continue;
            }
            if (!self.state.in_block) continue;
            if (std.mem.startsWith(u8, line, "@@ ")) {
                try self.finishHunk();
                try self.beginHunk(line);
                continue;
            }
            if (self.state.in_hunk) {
                try self.hunkLine(line);
                continue;
            }
            if (std.mem.startsWith(u8, line, "--- ")) {
                self.state.old_path = decodePatchPath(line[4..], &self.old_path_buffer);
                self.resolveBlock();
                continue;
            }
            if (std.mem.startsWith(u8, line, "+++ ")) {
                self.state.new_path = decodePatchPath(line[4..], &self.new_path_buffer);
                self.resolveBlock();
            }
        }
        try self.finishHunk();
    }

    fn resolveBlock(self: *Scan) void {
        std.debug.assert(self.state.in_block);
        if (self.state.new_path.len > 0) {
            if (self.path_index.get(self.state.new_path)) |position| {
                self.state.file_index = position;
                self.state.is_test = isTestPath(self.state.new_path);
                return;
            }
        }
        if (self.state.old_path.len > 0) {
            if (self.path_index.get(self.state.old_path)) |position| {
                self.state.file_index = position;
                self.state.is_test = isTestPath(self.state.old_path);
            }
        }
    }

    fn beginHunk(self: *Scan, line: []const u8) !void {
        std.debug.assert(self.state.in_block);
        const header = parseHunkHeader(line) orelse {
            self.state.in_hunk = false;
            return;
        };
        self.removed.clearRetainingCapacity();
        self.added.clearRetainingCapacity();
        self.state.in_hunk = true;
        self.state.old_line = header.old_start;
        self.state.new_line = header.new_start;
        self.state.new_start = header.new_start;
        self.state.removed_assertions = 0;
        self.state.added_assertions = 0;
        self.state.stripped_overflow = false;
        try self.appendHunkRange(header);
    }

    fn appendHunkRange(self: *Scan, header: HunkHeader) !void {
        std.debug.assert(self.state.in_hunk);
        if (self.hunk_ranges.items.len >= max_hunk_ranges) return;
        const position = self.state.file_index orelse return;
        std.debug.assert(position < self.files.len);
        const path = diffPath(self.files[position]);
        std.debug.assert(path.len > 0);
        try self.hunk_ranges.append(self.allocator, .{
            .path = path,
            .oldStart = header.old_start,
            .oldCount = header.old_count,
            .newStart = header.new_start,
            .newCount = header.new_count,
        });
    }

    fn hunkLine(self: *Scan, line: []const u8) !void {
        std.debug.assert(self.state.in_hunk);
        if (line.len == 0) {
            try self.finishHunk();
            return;
        }
        const body = line[1..];
        switch (line[0]) {
            '+' => {
                try self.addedLine(body);
                self.state.new_line = nextLine(self.state.new_line) orelse return self.finishHunk();
            },
            '-' => {
                try self.removedLine(body);
                self.state.old_line = nextLine(self.state.old_line) orelse return self.finishHunk();
            },
            ' ' => {
                self.probeHeader(body);
                self.state.old_line = nextLine(self.state.old_line) orelse return self.finishHunk();
                self.state.new_line = nextLine(self.state.new_line) orelse return self.finishHunk();
            },
            '\\' => {},
            else => try self.finishHunk(),
        }
    }

    fn probeHeader(self: *Scan, body: []const u8) void {
        const position = self.state.file_index orelse return;
        probeTopLines(&self.scans[position], body, self.state.new_line);
    }

    fn addedLine(self: *Scan, body: []const u8) !void {
        std.debug.assert(self.state.in_hunk);
        self.probeHeader(body);
        if (self.added.items.len < max_strip_lines()) {
            try self.added.append(self.allocator, body);
        } else {
            self.state.stripped_overflow = true;
        }
        if (self.state.is_test) {
            if (isAssertionLine(body)) self.state.added_assertions +|= 1;
            try self.collectWeakened(body);
            return;
        }
        const position = self.state.file_index orelse return;
        try self.collectEscapeHatches(position, body);
    }

    fn removedLine(self: *Scan, body: []const u8) !void {
        std.debug.assert(self.state.in_hunk);
        if (self.removed.items.len < max_strip_lines()) {
            try self.removed.append(self.allocator, body);
        } else {
            self.state.stripped_overflow = true;
        }
        if (!self.state.is_test) return;
        if (!isAssertionLine(body)) return;
        self.state.removed_assertions +|= 1;
    }

    fn collectEscapeHatches(self: *Scan, position: u32, body: []const u8) !void {
        if (body.len == 0) return;
        if (self.state.new_line == 0) return;
        for (escape_tokens) |entry| {
            if (!findEscape(body, entry)) continue;
            try self.appendEscape(position, entry.kind);
        }
        if (hasEmptyCatch(body)) try self.appendEscape(position, "empty-catch");
    }

    fn appendEscape(self: *Scan, position: u32, kind: []const u8) !void {
        std.debug.assert(kind.len > 0);
        std.debug.assert(self.state.new_line > 0);
        const scan = &self.scans[position];
        if (scan.escape_truncated) return;
        if (scan.escapes.items.len >= max_entries_per_file) {
            scan.escape_truncated = true;
            return;
        }
        try scan.escapes.append(self.allocator, .{
            .line = self.state.new_line,
            .kind = kind,
        });
    }

    fn collectWeakened(self: *Scan, body: []const u8) !void {
        std.debug.assert(self.state.is_test);
        if (self.state.new_line == 0) return;
        const position = self.state.file_index.?;
        for (weakened_tokens) |entry| {
            if (!findWeakened(body, entry)) continue;
            try self.appendWeakened(position, entry);
        }
    }

    fn appendWeakened(self: *Scan, position: u32, entry: WeakenedToken) !void {
        const scan = &self.scans[position];
        if (scan.weakened_truncated) return;
        if (scan.weakened.items.len >= max_entries_per_file) {
            scan.weakened_truncated = true;
            return;
        }
        try scan.weakened.append(self.allocator, .{
            .line = self.state.new_line,
            .kind = entry.kind,
            .reason = entry.reason,
        });
    }

    fn finishHunk(self: *Scan) !void {
        defer {
            self.removed.clearRetainingCapacity();
            self.added.clearRetainingCapacity();
            self.state.in_hunk = false;
        }
        if (!self.state.in_hunk) return;
        const position = self.state.file_index orelse return;
        const scan = &self.scans[position];
        scan.hunk_count +|= 1;
        const comparable = !self.state.stripped_overflow and
            self.removed.items.len > 0 and
            self.removed.items.len == self.added.items.len and
            allStrippedEqual(self.removed.items, self.added.items);
        if (!comparable) scan.formatting_only = false;
        if (!self.state.is_test) return;
        if (self.state.removed_assertions == 0) return;
        if (self.state.added_assertions != 0) return;
        if (self.state.new_start == 0) return;
        try self.appendAssertionRemoval(position);
    }

    fn appendAssertionRemoval(self: *Scan, position: u32) !void {
        const scan = &self.scans[position];
        if (scan.weakened_truncated) return;
        if (scan.weakened.items.len >= max_entries_per_file) {
            scan.weakened_truncated = true;
            return;
        }
        try scan.weakened.append(self.allocator, .{
            .line = self.state.new_start,
            .kind = "assertions-removed",
            .reason = "assertions deleted without replacement",
        });
    }
};

fn max_strip_lines() usize {
    return max_entries_per_file * 64;
}

fn probeTopLines(scan: *FileScan, body: []const u8, new_line: u32) void {
    if (scan.generated_marker) return;
    if (new_line == 0 or new_line > marker_probe_lines) return;
    if (!isCommentLine(body)) return;
    if (!containsGeneratedMarker(body)) return;
    scan.generated_marker = true;
}

fn isCommentLine(body: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, body, " \t");
    if (trimmed.len == 0) return false;
    for (comment_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

const comment_prefixes = [_][]const u8{
    "//",
    "#",
    "/*",
    "*",
    "--",
    "<!--",
    ";",
    "%",
    "REM ",
};

fn containsGeneratedMarker(body: []const u8) bool {
    if (std.mem.indexOf(u8, body, "@generated") != null) return true;
    if (std.mem.indexOf(u8, body, "DO NOT EDIT") != null) return true;
    return std.mem.indexOf(u8, body, "do not edit") != null;
}

fn nextLine(line: u32) ?u32 {
    return std.math.add(u32, line, 1) catch null;
}

fn trimCarriageReturn(line: []const u8) []const u8 {
    if (line.len == 0) return line;
    if (line[line.len - 1] != '\r') return line;
    return line[0 .. line.len - 1];
}

pub fn decodePatchPath(value: []const u8, buffer: []u8) []const u8 {
    if (value.len == 0) return "";
    if (std.mem.eql(u8, value, "/dev/null")) return "";
    if (value[0] != '"') return stripPatchPrefix(value);
    if (value.len < 2 or value[value.len - 1] != '"') return "";
    const inner = value[1 .. value.len - 1];
    var written: usize = 0;
    var index: usize = 0;
    while (index < inner.len) {
        const byte = inner[index];
        if (byte != '\\') {
            if (written == buffer.len) return "";
            buffer[written] = byte;
            written += 1;
            index += 1;
            continue;
        }
        index += 1;
        if (index >= inner.len) return "";
        const escaped = inner[index];
        if (escaped >= '0' and escaped <= '7') {
            if (index + 2 >= inner.len) return "";
            const digits = inner[index..][0..3];
            const parsed = std.fmt.parseInt(u8, digits, 8) catch return "";
            if (written == buffer.len) return "";
            buffer[written] = parsed;
            written += 1;
            index += 3;
            continue;
        }
        const decoded: u8 = switch (escaped) {
            '\\' => '\\',
            '"' => '"',
            't' => '\t',
            'n' => '\n',
            'r' => '\r',
            'a' => 0x07,
            'b' => 0x08,
            'f' => 0x0c,
            'v' => 0x0b,
            else => return "",
        };
        if (written == buffer.len) return "";
        buffer[written] = decoded;
        written += 1;
        index += 1;
    }
    return stripPatchPrefix(buffer[0..written]);
}

fn stripPatchPrefix(value: []const u8) []const u8 {
    if (std.mem.startsWith(u8, value, "a/")) return value[2..];
    if (std.mem.startsWith(u8, value, "b/")) return value[2..];
    return value;
}

fn parseHunkHeader(line: []const u8) ?HunkHeader {
    std.debug.assert(line.len > 0);
    if (line.len < 8 or line.len > max_hunk_header_bytes) return null;
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    var index: usize = 4;
    const old = parseRange(line, &index) orelse return null;
    if (index >= line.len or line[index] != ' ') return null;
    index += 1;
    if (index >= line.len or line[index] != '+') return null;
    index += 1;
    const new = parseRange(line, &index) orelse return null;
    if (index >= line.len or line[index] != ' ') return null;
    if (!std.mem.startsWith(u8, line[index..], " @@")) return null;
    return .{
        .old_start = old.start,
        .old_count = old.count,
        .new_start = new.start,
        .new_count = new.count,
    };
}

const max_hunk_header_bytes: usize = 512;

fn parseRange(line: []const u8, index: *usize) ?Range {
    const start = parseNumber(line, index) orelse return null;
    var count: u32 = 1;
    if (index.* < line.len and line[index.*] == ',') {
        index.* += 1;
        count = parseNumber(line, index) orelse return null;
    }
    return .{ .start = start, .count = count };
}

fn parseNumber(line: []const u8, index: *usize) ?u32 {
    const begin = index.*;
    while (index.* < line.len and line[index.*] >= '0' and line[index.*] <= '9') index.* += 1;
    if (index.* == begin) return null;
    if (index.* - begin > 9) return null;
    return std.fmt.parseInt(u32, line[begin..index.*], 10) catch null;
}

fn allStrippedEqual(removed: []const []const u8, added: []const []const u8) bool {
    std.debug.assert(removed.len == added.len);
    for (removed, added) |left, right| {
        if (!equalIgnoringWhitespace(left, right)) return false;
    }
    return true;
}

fn equalIgnoringWhitespace(left: []const u8, right: []const u8) bool {
    var left_index: usize = 0;
    var right_index: usize = 0;
    while (true) {
        skipWhitespace(left, &left_index);
        skipWhitespace(right, &right_index);
        if (left_index >= left.len or right_index >= right.len) {
            return left_index >= left.len and right_index >= right.len;
        }
        if (left[left_index] != right[right_index]) return false;
        left_index += 1;
        right_index += 1;
    }
}

fn skipWhitespace(body: []const u8, index: *usize) void {
    while (index.* < body.len and std.ascii.isWhitespace(body[index.*])) index.* += 1;
}

const lockfile_names = [_][]const u8{
    "package-lock.json",
    "yarn.lock",
    "pnpm-lock.yaml",
    "Cargo.lock",
    "Gemfile.lock",
    "go.sum",
    "poetry.lock",
    "uv.lock",
    "composer.lock",
};

const generated_directories = [_][]const u8{
    "dist/",
    "vendor/",
    "node_modules/",
    "target/",
    ".next/",
};

const build_artifact_extensions = [_][]const u8{
    ".o",
    ".a",
    ".so",
    ".dylib",
    ".dll",
    ".exe",
    ".class",
    ".pyc",
    ".jar",
    ".war",
};

pub fn isLockfilePath(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    const base = std.fs.path.basename(path);
    for (lockfile_names) |name| {
        if (std.mem.eql(u8, base, name)) return true;
    }
    return false;
}

pub fn isGeneratedPath(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".min.js")) return true;
    if (std.mem.endsWith(u8, base, ".min.css")) return true;
    if (std.mem.indexOf(u8, base, ".pb.") != null) return true;
    if (std.mem.indexOf(u8, base, ".generated.") != null) return true;
    if (std.mem.endsWith(u8, base, ".generated")) return true;
    for (generated_directories) |directory| {
        if (hasDirectoryFragment(path, directory)) return true;
    }
    for (build_artifact_extensions) |extension| {
        if (std.mem.endsWith(u8, base, extension)) return true;
    }
    return false;
}

fn classifyNoise(
    file: review_git.DiffFileSummary,
    scan: *const FileScan,
) ?signals_schema.NoiseKind {
    const path = diffPath(file);
    std.debug.assert(path.len > 0);
    if (isLockfilePath(path)) return .lockfile;
    if (scan.generated_marker) return .generated;
    if (isGeneratedPath(path)) return .generated;
    if (isPureRename(file)) return .rename_only;
    if (scan.hunk_count > 0 and scan.formatting_only) return .formatting_only;
    return null;
}

fn isPureRename(file: review_git.DiffFileSummary) bool {
    if (file.status != .renamed) return false;
    return file.additions == 0 and file.deletions == 0;
}

fn needsTestPairing(file: review_git.DiffFileSummary) bool {
    if (!hasContentChange(file)) return false;
    return switch (file.status) {
        .added, .modified, .renamed, .copied, .type_changed => true,
        .deleted, .unmerged, .unknown => false,
    };
}

fn hasContentChange(file: review_git.DiffFileSummary) bool {
    return file.additions > 0 or file.deletions > 0;
}

const auth_tokens = [_][]const u8{
    "auth",
    "oauth",
    "jwt",
    "rbac",
    "permission",
    "permissions",
    "crypto",
    "session",
    "sessions",
    "authenticate",
    "authentication",
    "authorization",
};

const config_names = [_][]const u8{
    "package.json",
    "build.zig",
    "Cargo.toml",
    "pom.xml",
};

pub fn classifyHighRiskPath(path: []const u8) ?signals_schema.HighRiskPathKind {
    std.debug.assert(path.len > 0);
    if (isMigrationPath(path)) return .migration;
    if (isAuthPath(path)) return .auth;
    if (isCiPath(path)) return .ci;
    if (isSchemaPath(path)) return .schema;
    if (isConfigPath(path)) return .config;
    return null;
}

fn isMigrationPath(path: []const u8) bool {
    if (hasDirectoryFragment(path, "migrations/")) return true;
    if (hasDirectoryFragment(path, "migration/")) return true;
    return hasDirectoryFragment(path, "db/migrate/");
}

fn isAuthPath(path: []const u8) bool {
    for (auth_tokens) |token| {
        if (pathToken(path, token)) return true;
    }
    return false;
}

fn isCiPath(path: []const u8) bool {
    if (hasDirectoryFragment(path, ".github/workflows/")) return true;
    if (hasDirectoryFragment(path, "terraform/")) return true;
    if (hasDirectoryFragment(path, "k8s/")) return true;
    const base = std.fs.path.basename(path);
    if (std.mem.eql(u8, base, "Dockerfile")) return true;
    return std.mem.startsWith(u8, base, "Dockerfile.");
}

fn isSchemaPath(path: []const u8) bool {
    if (hasDirectoryFragment(path, "schemas/")) return true;
    if (hasDirectoryFragment(path, "schema/")) return true;
    const extension = std.fs.path.extension(path);
    if (std.mem.eql(u8, extension, ".sql")) return true;
    if (std.mem.eql(u8, extension, ".proto")) return true;
    return std.mem.eql(u8, extension, ".graphql");
}

fn isConfigPath(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    if (std.mem.startsWith(u8, base, ".env")) return true;
    for (config_names) |name| {
        if (std.mem.eql(u8, base, name)) return true;
    }
    return false;
}

fn hasDirectoryFragment(path: []const u8, fragment: []const u8) bool {
    std.debug.assert(fragment.len > 0);
    std.debug.assert(std.mem.endsWith(u8, fragment, "/"));
    var index: usize = 0;
    while (index < path.len) {
        const found = std.mem.indexOfPos(u8, path, index, fragment) orelse return false;
        if (found == 0 or path[found - 1] == '/') return true;
        index = found + 1;
    }
    return false;
}

fn pathToken(path: []const u8, token: []const u8) bool {
    std.debug.assert(token.len > 0);
    var index: usize = 0;
    while (index < path.len) {
        const found = indexOfIgnoreCase(path, index, token) orelse return false;
        if (letterBoundary(path, found, token.len)) return true;
        index = found + 1;
    }
    return false;
}

fn indexOfIgnoreCase(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    std.debug.assert(needle.len > 0);
    if (needle.len > haystack.len) return null;
    var index = start;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index..][0..needle.len], needle)) return index;
    }
    return null;
}

fn letterBoundary(haystack: []const u8, found: usize, length: usize) bool {
    if (found > 0 and std.ascii.isAlphabetic(haystack[found - 1])) {
        const camel = std.ascii.isUpper(haystack[found]) and std.ascii.isLower(haystack[found - 1]);
        if (!camel) return false;
    }
    const end = found + length;
    if (end < haystack.len and std.ascii.isAlphabetic(haystack[end])) {
        const camel = std.ascii.isUpper(haystack[end]) and std.ascii.isLower(haystack[end - 1]);
        if (!camel) return false;
    }
    return true;
}

const test_suffixes = [_][]const u8{ ".test", ".spec", "_test", "_spec" };
const test_directories = [_][]const u8{ "test", "tests", "__tests__", "spec" };

pub fn isTestPath(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    const base = std.fs.path.basename(path);
    if (std.mem.indexOf(u8, base, "_test.") != null) return true;
    if (std.mem.indexOf(u8, base, "_spec.") != null) return true;
    if (std.mem.indexOf(u8, base, ".test.") != null) return true;
    if (std.mem.indexOf(u8, base, ".spec.") != null) return true;

    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) continue;
        for (test_directories) |directory| {
            if (std.mem.eql(u8, segment, directory)) return true;
        }
    }
    return false;
}

const code_extensions = [_][]const u8{
    ".c",  ".cc",    ".cpp",   ".cs",  ".cts", ".go",  ".h",   ".hpp", ".java",
    ".js", ".jsx",   ".kt",    ".kts", ".mjs", ".mts", ".php", ".py",  ".rb",
    ".rs", ".scala", ".swift", ".ts",  ".tsx", ".zig",
};

pub fn isCodePath(path: []const u8) bool {
    std.debug.assert(path.len > 0);
    if (isTestPath(path)) return false;
    const extension = std.fs.path.extension(path);
    if (extension.len == 0) return false;
    for (code_extensions) |candidate| {
        if (std.mem.eql(u8, extension, candidate)) return true;
    }
    return false;
}

fn matchingTestTouched(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    path: []const u8,
) bool {
    std.debug.assert(path.len > 0);
    var buffer: [max_path_bytes]u8 = undefined;
    if (colocatedTestTouched(index, files, path, &buffer)) return true;
    return mirroredTestTouched(index, files, path, &buffer);
}

fn touchedTest(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    candidate: []const u8,
) bool {
    const position = index.get(candidate) orelse return false;
    std.debug.assert(position < files.len);
    return files[position].status != .deleted;
}

fn colocatedTestTouched(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    path: []const u8,
    buffer: []u8,
) bool {
    const base = std.fs.path.basename(path);
    const extension = std.fs.path.extension(base);
    if (extension.len == 0) return false;
    const stem = base[0 .. base.len - extension.len];
    if (std.fs.path.dirname(path)) |dir| {
        if (siblingTestTouched(index, files, buffer, dir, stem, extension)) return true;
        return nestedTestTouched(index, files, buffer, dir, stem, extension);
    }
    for (test_suffixes) |suffix| {
        const args = .{ stem, suffix, extension };
        if (candidateTouched(index, files, buffer, "{s}{s}{s}", args)) return true;
    }
    return nestedTestTouched(index, files, buffer, "", stem, extension);
}

fn siblingTestTouched(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    buffer: []u8,
    directory: []const u8,
    stem: []const u8,
    extension: []const u8,
) bool {
    for (test_suffixes) |suffix| {
        const pattern = "{s}/{s}{s}{s}";
        const args = .{ directory, stem, suffix, extension };
        if (candidateTouched(index, files, buffer, pattern, args)) return true;
    }
    return false;
}

fn nestedTestTouched(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    buffer: []u8,
    directory: []const u8,
    stem: []const u8,
    extension: []const u8,
) bool {
    for (test_directories) |test_directory| {
        for (test_suffixes) |suffix| {
            if (directory.len == 0) {
                const pattern = "{s}/{s}{s}{s}";
                const args = .{ test_directory, stem, suffix, extension };
                if (candidateTouched(index, files, buffer, pattern, args)) return true;
                continue;
            }
            const pattern = "{s}/{s}/{s}{s}{s}";
            const args = .{ directory, test_directory, stem, suffix, extension };
            if (candidateTouched(index, files, buffer, pattern, args)) return true;
        }
    }
    return false;
}

fn candidateTouched(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    buffer: []u8,
    comptime pattern: []const u8,
    args: anytype,
) bool {
    const candidate = std.fmt.bufPrint(buffer, pattern, args) catch return false;
    return touchedTest(index, files, candidate);
}

fn mirroredTestTouched(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    path: []const u8,
    buffer: []u8,
) bool {
    const base = std.fs.path.basename(path);
    const extension = std.fs.path.extension(base);
    if (extension.len == 0) return false;
    const stem = base[0 .. base.len - extension.len];

    if (std.mem.startsWith(u8, path, "src/")) {
        if (mirroredCandidate(index, files, path[4..], stem, extension, "", buffer)) return true;
    }
    if (std.mem.indexOf(u8, path, "/src/")) |found| {
        const prefix = path[0 .. found + 1];
        const rest = path[found + 5 ..];
        if (mirroredCandidate(index, files, rest, stem, extension, prefix, buffer)) return true;
    }
    return false;
}

fn mirroredCandidate(
    index: *const std.StringHashMapUnmanaged(u32),
    files: []const review_git.DiffFileSummary,
    rest: []const u8,
    stem: []const u8,
    extension: []const u8,
    prefix: []const u8,
    buffer: []u8,
) bool {
    std.debug.assert(rest.len > 0);
    const directory = std.fs.path.dirname(rest);
    for (test_directories) |root| {
        for (test_suffixes) |suffix| {
            if (directory) |dir| {
                const pattern = "{s}{s}/{s}/{s}{s}{s}";
                const args = .{ prefix, root, dir, stem, suffix, extension };
                if (candidateTouched(index, files, buffer, pattern, args)) return true;
            } else {
                const pattern = "{s}{s}/{s}{s}{s}";
                const args = .{ prefix, root, stem, suffix, extension };
                if (candidateTouched(index, files, buffer, pattern, args)) return true;
            }
        }
    }
    return false;
}

const EscapeClass = enum { marker, directive, code };

const EscapeToken = struct {
    token: []const u8,
    kind: []const u8,
    class: EscapeClass,
    bounded: bool,
};

const escape_tokens = [_]EscapeToken{
    .{ .token = "TODO", .kind = "todo", .class = .marker, .bounded = true },
    .{ .token = "FIXME", .kind = "fixme", .class = .marker, .bounded = true },
    .{ .token = "HACK", .kind = "hack", .class = .marker, .bounded = true },
    .{ .token = "XXX", .kind = "xxx", .class = .marker, .bounded = true },
    .{ .token = "@ts-ignore", .kind = "ts-ignore", .class = .directive, .bounded = false },
    .{
        .token = "@ts-expect-error",
        .kind = "ts-expect-error",
        .class = .directive,
        .bounded = false,
    },
    .{
        .token = "eslint-disable",
        .kind = "eslint-disable",
        .class = .directive,
        .bounded = false,
    },
    .{ .token = "nolint", .kind = "nolint", .class = .directive, .bounded = false },
    .{
        .token = "@SuppressWarnings",
        .kind = "suppress-warnings",
        .class = .directive,
        .bounded = false,
    },
    .{
        .token = "rubocop:disable",
        .kind = "rubocop-disable",
        .class = .directive,
        .bounded = false,
    },
    .{
        .token = "catch unreachable",
        .kind = "catch-unreachable",
        .class = .code,
        .bounded = false,
    },
    .{ .token = ".unwrap()", .kind = "unwrap", .class = .code, .bounded = false },
};

const WeakenedToken = struct {
    token: []const u8,
    kind: []const u8,
    reason: []const u8,
    bounded: bool,
    runner: bool,
};

const weakened_tokens = [_]WeakenedToken{
    .{
        .token = ".skip(",
        .kind = "skip",
        .reason = "test skipped",
        .bounded = false,
        .runner = true,
    },
    .{
        .token = ".only(",
        .kind = "only",
        .reason = "test focused",
        .bounded = false,
        .runner = true,
    },
    .{
        .token = "xit(",
        .kind = "xit",
        .reason = "test skipped",
        .bounded = true,
        .runner = false,
    },
    .{
        .token = "xdescribe(",
        .kind = "xdescribe",
        .reason = "suite skipped",
        .bounded = true,
        .runner = false,
    },
    .{
        .token = "@Disabled",
        .kind = "disabled",
        .reason = "test disabled",
        .bounded = true,
        .runner = false,
    },
    .{
        .token = "@Ignore",
        .kind = "ignore",
        .reason = "test ignored",
        .bounded = true,
        .runner = false,
    },
    .{
        .token = "t.Skip",
        .kind = "t-skip",
        .reason = "test skipped",
        .bounded = false,
        .runner = false,
    },
    .{
        .token = "error.SkipZigTest",
        .kind = "zig-skip",
        .reason = "test skipped",
        .bounded = false,
        .runner = false,
    },
};

const test_runner_names = [_][]const u8{
    "it",
    "test",
    "describe",
    "context",
    "spec",
    "suite",
    "scenario",
    "xit",
    "xtest",
    "xdescribe",
    "fit",
    "fdescribe",
};

fn findEscape(body: []const u8, entry: EscapeToken) bool {
    var index: usize = 0;
    while (index < body.len) {
        const found = std.mem.indexOfPos(u8, body, index, entry.token) orelse return false;
        const bounded = !entry.bounded or codeTokenBoundary(body, found, entry.token.len);
        if (bounded and escapeAllowed(entry.class, body, found)) return true;
        index = found + 1;
    }
    return false;
}

fn escapeAllowed(class: EscapeClass, body: []const u8, position: usize) bool {
    const zone = zoneAt(body, position);
    return switch (class) {
        .marker, .directive => zone != .string,
        .code => zone == .code,
    };
}

fn findWeakened(body: []const u8, entry: WeakenedToken) bool {
    var index: usize = 0;
    while (index < body.len) {
        const found = std.mem.indexOfPos(u8, body, index, entry.token) orelse return false;
        const bounded = !entry.bounded or codeTokenBoundary(body, found, entry.token.len);
        if (bounded and weakenedAllowed(entry, body, found)) return true;
        index = found + 1;
    }
    return false;
}

fn weakenedAllowed(entry: WeakenedToken, body: []const u8, position: usize) bool {
    if (zoneAt(body, position) != .code) return false;
    if (!entry.runner) return true;
    return runnerChain(body, position);
}

fn runnerChain(body: []const u8, position: usize) bool {
    var start = position;
    while (start > 0) {
        const previous = body[start - 1];
        if (!isIdentifierByte(previous) and previous != '.') break;
        start -= 1;
    }
    if (start == position) return false;
    var end = start;
    while (end < position and isIdentifierByte(body[end])) end += 1;
    const receiver = body[start..end];
    for (test_runner_names) |name| {
        if (std.mem.eql(u8, receiver, name)) return true;
    }
    return false;
}

fn codeTokenBoundary(body: []const u8, found: usize, length: usize) bool {
    if (found > 0 and isIdentifierByte(body[found - 1])) return false;
    const end = found + length;
    if (end < body.len and isIdentifierByte(body[end])) return false;
    return true;
}

fn isIdentifierByte(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;
    return byte == '_';
}

const Zone = enum { code, string, comment };

fn zoneAt(body: []const u8, position: usize) Zone {
    std.debug.assert(position <= body.len);
    var index: usize = 0;
    while (index < position and index < body.len) {
        const byte = body[index];
        if (byte == '/' and index + 1 < body.len and body[index + 1] == '/') return .comment;
        if (byte == '#' and hashCommentAt(body, index)) return .comment;
        if (byte == '"' or byte == '`') {
            index = skipQuoted(body, index, byte);
            if (index > position) return .string;
            continue;
        }
        if (byte == '\'' and charLiteralAt(body, index)) {
            index = skipQuoted(body, index, '\'');
            if (index > position) return .string;
            continue;
        }
        if (rawStringAt(body, index)) {
            index = skipRawString(body, index);
            if (index > position) return .string;
            continue;
        }
        index += 1;
    }
    return .code;
}

fn hashCommentAt(body: []const u8, index: usize) bool {
    std.debug.assert(body[index] == '#');
    if (index + 1 < body.len and body[index + 1] == '[') return false;
    if (index == 0) return true;
    const previous = body[index - 1];
    if (std.ascii.isWhitespace(previous)) return true;
    return previous == ';' or previous == ',' or previous == ')';
}

fn charLiteralAt(body: []const u8, index: usize) bool {
    std.debug.assert(body[index] == '\'');
    if (index + 2 >= body.len) return false;
    if (body[index + 1] == '\\') {
        return index + 3 < body.len and body[index + 3] == '\'';
    }
    return body[index + 2] == '\'';
}

fn rawStringAt(body: []const u8, index: usize) bool {
    if (body[index] != 'r') return false;
    if (index > 0 and isIdentifierByte(body[index - 1])) return false;
    if (index + 1 >= body.len) return false;
    return body[index + 1] == '"' or body[index + 1] == '#';
}

fn skipQuoted(body: []const u8, start: usize, quote: u8) usize {
    std.debug.assert(body[start] == quote);
    var index = start + 1;
    while (index < body.len) : (index += 1) {
        if (body[index] == '\\') {
            index += 1;
            continue;
        }
        if (body[index] == quote) return index + 1;
    }
    return body.len;
}

fn skipRawString(body: []const u8, start: usize) usize {
    std.debug.assert(body[start] == 'r');
    var index = start + 1;
    var hashes: usize = 0;
    while (index < body.len and body[index] == '#') : (index += 1) hashes += 1;
    if (index >= body.len or body[index] != '"') return start + 1;
    index += 1;
    while (index < body.len) : (index += 1) {
        if (body[index] != '"') continue;
        var closing = index + 1;
        var matched: usize = 0;
        while (matched < hashes and closing < body.len and body[closing] == '#') : (closing += 1) {
            matched += 1;
        }
        if (matched == hashes) return closing;
    }
    return body.len;
}

fn hasEmptyCatch(body: []const u8) bool {
    var index: usize = 0;
    while (index < body.len) {
        const found = std.mem.indexOfPos(u8, body, index, "catch") orelse break;
        const after = found + "catch".len;
        const bounded = codeTokenBoundary(body, found, "catch".len);
        if (bounded and zoneAt(body, found) == .code and emptyCatchAfter(body, after)) return true;
        index = found + 1;
    }
    return hasEmptyRescue(body);
}

fn emptyCatchAfter(body: []const u8, start: usize) bool {
    var index = start;
    skipWhitespace(body, &index);
    if (index >= body.len) return false;
    if (body[index] == '{') return emptyBracesAfter(body, index);
    if (body[index] != '(') return false;
    const open = index;
    if (!skipParentheses(body, &index)) return false;
    const inner = body[open + 1 .. index - 1];
    if (emptyArrowBody(inner)) return true;
    var after = index;
    skipWhitespace(body, &after);
    if (after >= body.len or body[after] != '{') return false;
    return emptyBracesAfter(body, after);
}

fn emptyBracesAfter(body: []const u8, start: usize) bool {
    std.debug.assert(start < body.len);
    std.debug.assert(body[start] == '{');
    var index = start + 1;
    skipWhitespace(body, &index);
    return index < body.len and body[index] == '}';
}

fn emptyArrowBody(inner: []const u8) bool {
    const arrow = std.mem.indexOf(u8, inner, "=>") orelse return false;
    var index = arrow + 2;
    skipWhitespace(inner, &index);
    if (index >= inner.len or inner[index] != '{') return false;
    return emptyBracesAfter(inner, index);
}

fn skipParentheses(body: []const u8, index: *usize) bool {
    std.debug.assert(index.* < body.len);
    if (body[index.*] != '(') return false;
    var depth: u32 = 0;
    while (index.* < body.len) : (index.* += 1) {
        const byte = body[index.*];
        if (byte == '(') depth +|= 1;
        if (byte != ')') continue;
        depth -|= 1;
        if (depth == 0) {
            index.* += 1;
            return true;
        }
    }
    return false;
}

fn hasEmptyRescue(body: []const u8) bool {
    var index: usize = 0;
    while (index < body.len) {
        const found = std.mem.indexOfPos(u8, body, index, "rescue") orelse return false;
        const after = found + "rescue".len;
        if (zoneAt(body, found) == .code and emptyRescueAfter(body, after)) return true;
        index = found + 1;
    }
    return false;
}

fn emptyRescueAfter(body: []const u8, start: usize) bool {
    var index = start;
    skipWhitespace(body, &index);
    if (std.mem.startsWith(u8, body[index..], "=>")) {
        index += 2;
        skipWhitespace(body, &index);
        if (index >= body.len or body[index] != ';') return false;
        index += 1;
        skipWhitespace(body, &index);
        return std.mem.startsWith(u8, body[index..], "end");
    }
    if (index < body.len and body[index] == ';') {
        index += 1;
        skipWhitespace(body, &index);
        return std.mem.startsWith(u8, body[index..], "end");
    }
    if (!std.mem.startsWith(u8, body[index..], "end")) return false;
    const after = index + "end".len;
    return after >= body.len or !isIdentifierByte(body[after]);
}

const assertion_tokens = [_][]const u8{ "assert", "expect" };

fn isAssertionLine(body: []const u8) bool {
    for (assertion_tokens) |token| {
        if (std.mem.indexOf(u8, body, token) != null) return true;
    }
    return false;
}

fn escapeEntryLessThan(_: void, left: EscapeEntry, right: EscapeEntry) bool {
    if (left.line != right.line) return left.line < right.line;
    return std.mem.order(u8, left.kind, right.kind) == .lt;
}

fn weakenedEntryLessThan(_: void, left: WeakenedEntry, right: WeakenedEntry) bool {
    if (left.line != right.line) return left.line < right.line;
    const kind_order = std.mem.order(u8, left.kind, right.kind);
    if (kind_order != .eq) return kind_order == .lt;
    return std.mem.order(u8, left.reason, right.reason) == .lt;
}

fn sameEscape(left: EscapeEntry, right: EscapeEntry) bool {
    if (left.line != right.line) return false;
    return std.mem.eql(u8, left.kind, right.kind);
}

fn sameWeakened(left: WeakenedEntry, right: WeakenedEntry) bool {
    if (left.line != right.line) return false;
    if (!std.mem.eql(u8, left.kind, right.kind)) return false;
    return std.mem.eql(u8, left.reason, right.reason);
}

fn collectEscapeHatches(
    allocator: std.mem.Allocator,
    scan: *FileScan,
) std.mem.Allocator.Error![]const scorer.EscapeHatch {
    if (scan.escapes.items.len == 0) return &.{};
    std.mem.sort(EscapeEntry, scan.escapes.items, {}, escapeEntryLessThan);
    var unique: usize = 0;
    for (scan.escapes.items, 0..) |entry, index| {
        std.debug.assert(entry.line > 0);
        std.debug.assert(entry.kind.len > 0);
        if (index > 0 and sameEscape(scan.escapes.items[index - 1], entry)) continue;
        unique += 1;
    }
    if (scan.escape_truncated) unique += 1;
    const result = try allocator.alloc(scorer.EscapeHatch, unique);
    var filled: usize = 0;
    for (scan.escapes.items, 0..) |entry, index| {
        if (index > 0 and sameEscape(scan.escapes.items[index - 1], entry)) continue;
        result[filled] = .{ .line = entry.line, .kind = entry.kind };
        filled += 1;
    }
    if (scan.escape_truncated) {
        const last = scan.escapes.items[scan.escapes.items.len - 1];
        result[filled] = .{ .line = last.line, .kind = truncated_kind };
        filled += 1;
    }
    std.debug.assert(filled == unique);
    return result;
}

fn collectWeakenedTests(
    allocator: std.mem.Allocator,
    scan: *FileScan,
) std.mem.Allocator.Error![]const scorer.WeakenedTest {
    if (scan.weakened.items.len == 0) return &.{};
    std.mem.sort(WeakenedEntry, scan.weakened.items, {}, weakenedEntryLessThan);
    var unique: usize = 0;
    for (scan.weakened.items, 0..) |entry, index| {
        std.debug.assert(entry.line > 0);
        std.debug.assert(entry.kind.len > 0);
        if (index > 0 and sameWeakened(scan.weakened.items[index - 1], entry)) continue;
        unique += 1;
    }
    if (scan.weakened_truncated) unique += 1;
    const result = try allocator.alloc(scorer.WeakenedTest, unique);
    var filled: usize = 0;
    for (scan.weakened.items, 0..) |entry, index| {
        if (index > 0 and sameWeakened(scan.weakened.items[index - 1], entry)) continue;
        result[filled] = .{ .line = entry.line, .kind = entry.kind, .reason = entry.reason };
        filled += 1;
    }
    if (scan.weakened_truncated) {
        const last = scan.weakened.items[scan.weakened.items.len - 1];
        result[filled] = .{
            .line = last.line,
            .kind = truncated_kind,
            .reason = "additional weakened tests truncated",
        };
        filled += 1;
    }
    std.debug.assert(filled == unique);
    return result;
}
