const std = @import("std");
const nav_index = @import("../../nav/nav_index.zig");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const diff_heuristics = @import("diff_heuristics.zig");
const signals_schema = @import("schema.zig");

pub const max_changed_symbols: usize = 10;
pub const max_candidates_per_file: usize = 512;

pub const HunkRange = diff_heuristics.HunkRange;

pub const FunctionDelta = struct {
    path: []const u8,
    startLine: u32,
    endLine: u32,
    signatureChanged: bool,
};

pub const FileFanIn = struct {
    path: []const u8,
    maxFanIn: ?u32 = null,
    changedSymbols: []const signals_schema.FanInSymbol = &.{},
};

pub const Result = struct {
    files: []const FileFanIn = &.{},

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        for (self.files) |file| {
            if (file.changedSymbols.len > 0) allocator.free(file.changedSymbols);
        }
        if (self.files.len > 0) allocator.free(self.files);
        self.files = &.{};
    }
};

const RefCount = struct {
    caller_files: u32 = 0,
    total_refs: u32 = 0,
};

pub fn analyze(
    allocator: std.mem.Allocator,
    head_nav: ?*const nav_index.Snapshot,
    base_nav: ?*const nav_index.Snapshot,
    diff_files: []const review_git.DiffFileSummary,
    changed_hunk_ranges: []const HunkRange,
    function_deltas: []const FunctionDelta,
) std.mem.Allocator.Error!Result {
    std.debug.assert(diff_files.len <= review_schema.max_records);
    std.debug.assert(changed_hunk_ranges.len <= diff_heuristics.max_hunk_ranges);
    std.debug.assert(function_deltas.len <= review_schema.max_records);
    if (head_nav == null and base_nav == null) return .{};
    if (diff_files.len == 0) return .{};

    var files: std.ArrayList(FileFanIn) = .empty;
    errdefer {
        for (files.items) |file| {
            if (file.changedSymbols.len > 0) allocator.free(file.changedSymbols);
        }
        files.deinit(allocator);
    }
    try files.ensureTotalCapacity(allocator, @intCast(diff_files.len));
    for (diff_files) |diff_file| {
        files.appendAssumeCapacity(try analyzeFile(
            allocator,
            head_nav,
            base_nav,
            diff_file,
            changed_hunk_ranges,
            function_deltas,
        ));
    }
    return .{ .files = try files.toOwnedSlice(allocator) };
}

fn analyzeFile(
    allocator: std.mem.Allocator,
    head_nav: ?*const nav_index.Snapshot,
    base_nav: ?*const nav_index.Snapshot,
    diff_file: review_git.DiffFileSummary,
    changed_hunk_ranges: []const HunkRange,
    function_deltas: []const FunctionDelta,
) std.mem.Allocator.Error!FileFanIn {
    const path = diffPath(diff_file);
    if (path.len == 0) return .{ .path = path };

    var candidates: std.ArrayList(signals_schema.FanInSymbol) = .empty;
    defer candidates.deinit(allocator);
    var files_seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer files_seen.deinit(allocator);

    if (head_nav) |nav| {
        try collectHead(
            allocator,
            &candidates,
            &files_seen,
            nav,
            path,
            changed_hunk_ranges,
            function_deltas,
            base_nav,
        );
    }
    if (base_nav) |nav| {
        try collectBase(
            allocator,
            &candidates,
            &files_seen,
            nav,
            diff_file,
            path,
            changed_hunk_ranges,
            head_nav,
        );
    }

    const changed_symbols = try finalizeSymbols(allocator, candidates.items);
    errdefer if (changed_symbols.len > 0) allocator.free(changed_symbols);

    const covered = (head_nav != null and head_nav.?.findFileId(path) != null) or
        (base_nav != null and base_nav.?.findFileId(basePath(diff_file, path)) != null);
    if (!covered) return .{ .path = path, .changedSymbols = changed_symbols };

    var max_fan_in: u32 = 0;
    for (changed_symbols) |entry| {
        if (entry.symbol.callerFiles > max_fan_in) max_fan_in = entry.symbol.callerFiles;
    }
    return .{ .path = path, .maxFanIn = max_fan_in, .changedSymbols = changed_symbols };
}

fn collectHead(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(signals_schema.FanInSymbol),
    files_seen: *std.AutoHashMapUnmanaged(u32, void),
    nav: *const nav_index.Snapshot,
    path: []const u8,
    changed_hunk_ranges: []const HunkRange,
    function_deltas: []const FunctionDelta,
    base_nav: ?*const nav_index.Snapshot,
) std.mem.Allocator.Error!void {
    std.debug.assert(path.len > 0);
    const file_id = nav.findFileId(path) orelse return;
    for (nav.files[file_id].occurrences) |occurrence| {
        if (!occurrence.is_definition) continue;
        std.debug.assert(occurrence.symbol_id < nav.symbols.len);
        const symbol = nav.symbols[occurrence.symbol_id];
        if (symbol.external) continue;
        if (symbol.name.len == 0) continue;
        const def_file = symbol.def_file orelse continue;
        if (def_file != file_id) continue;
        const def_range = symbol.def_range orelse continue;
        const start_line = def_range.start_line +| 1;
        const end_line = def_range.end_line +| 1;
        if (end_line < start_line) continue;
        if (!overlapsNewHunk(path, start_line, end_line, changed_hunk_ranges) and
            !overlapsFunction(path, start_line, end_line, function_deltas)) continue;
        if (candidates.items.len >= max_candidates_per_file) continue;

        const counts = try countReferences(allocator, nav, occurrence.symbol_id, def_file, files_seen);
        var changed = signatureChangedAt(path, start_line, end_line, function_deltas);
        if (!changed) changed = definitionReplaced(base_nav, path, start_line, end_line, symbol.name);
        try candidates.append(allocator, .{
            .symbol = .{
                .symbolName = symbol.name,
                .file = path,
                .line = start_line,
                .callerFiles = counts.caller_files,
                .totalRefs = counts.total_refs,
                .signatureOrDefChanged = changed,
            },
            .side = .new,
        });
    }
}

fn collectBase(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(signals_schema.FanInSymbol),
    files_seen: *std.AutoHashMapUnmanaged(u32, void),
    nav: *const nav_index.Snapshot,
    diff_file: review_git.DiffFileSummary,
    path: []const u8,
    changed_hunk_ranges: []const HunkRange,
    head_nav: ?*const nav_index.Snapshot,
) std.mem.Allocator.Error!void {
    std.debug.assert(path.len > 0);
    const base_path = basePath(diff_file, path);
    if (base_path.len == 0) return;
    const file_id = nav.findFileId(base_path) orelse return;
    for (nav.files[file_id].occurrences) |occurrence| {
        if (!occurrence.is_definition) continue;
        std.debug.assert(occurrence.symbol_id < nav.symbols.len);
        const symbol = nav.symbols[occurrence.symbol_id];
        if (symbol.external) continue;
        if (symbol.name.len == 0) continue;
        const def_file = symbol.def_file orelse continue;
        if (def_file != file_id) continue;
        const def_range = symbol.def_range orelse continue;
        const start_line = def_range.start_line +| 1;
        const end_line = def_range.end_line +| 1;
        if (end_line < start_line) continue;
        if (!overlapsOldHunk(path, start_line, end_line, changed_hunk_ranges)) continue;
        if (headHasDefinition(head_nav, path, symbol.name)) continue;
        if (candidates.items.len >= max_candidates_per_file) continue;
        const counts = try countReferences(allocator, nav, occurrence.symbol_id, def_file, files_seen);
        if (counts.caller_files == 0) continue;
        try candidates.append(allocator, .{
            .symbol = .{
                .symbolName = symbol.name,
                .file = base_path,
                .line = start_line,
                .callerFiles = counts.caller_files,
                .totalRefs = counts.total_refs,
                .signatureOrDefChanged = true,
            },
            .side = .old,
        });
    }
}

fn countReferences(
    allocator: std.mem.Allocator,
    nav: *const nav_index.Snapshot,
    symbol_id: u32,
    def_file: u32,
    files_seen: *std.AutoHashMapUnmanaged(u32, void),
) std.mem.Allocator.Error!RefCount {
    files_seen.clearRetainingCapacity();
    var counts: RefCount = .{};
    for (nav.refsForSymbol(symbol_id)) |ref| {
        if (ref.file_id == def_file) continue;
        counts.total_refs +|= 1;
        try files_seen.put(allocator, ref.file_id, {});
    }
    std.debug.assert(files_seen.count() <= nav_index.max_records);
    counts.caller_files = @intCast(files_seen.count());
    return counts;
}

fn finalizeSymbols(
    allocator: std.mem.Allocator,
    candidates: []const signals_schema.FanInSymbol,
) std.mem.Allocator.Error![]const signals_schema.FanInSymbol {
    std.debug.assert(candidates.len <= review_schema.max_records);
    if (candidates.len == 0) return &.{};

    var buffer: std.ArrayList(signals_schema.FanInSymbol) = .empty;
    defer buffer.deinit(allocator);
    try buffer.ensureTotalCapacity(allocator, @intCast(candidates.len));
    for (candidates) |candidate| {
        std.debug.assert(candidate.symbol.line > 0);
        std.debug.assert(candidate.symbol.symbolName.len > 0);
        var merged = false;
        for (buffer.items) |*prior| {
            if (!sameSite(prior.symbol, candidate.symbol)) continue;
            prior.symbol.callerFiles = @max(prior.symbol.callerFiles, candidate.symbol.callerFiles);
            prior.symbol.totalRefs = @max(prior.symbol.totalRefs, candidate.symbol.totalRefs);
            prior.symbol.signatureOrDefChanged =
                prior.symbol.signatureOrDefChanged or candidate.symbol.signatureOrDefChanged;
            if (candidate.side == .new) prior.side = .new;
            merged = true;
            break;
        }
        if (!merged) buffer.appendAssumeCapacity(candidate);
    }

    std.mem.sort(signals_schema.FanInSymbol, buffer.items, {}, symbolLessThan);
    const kept = @min(buffer.items.len, max_changed_symbols);
    std.debug.assert(kept > 0);
    return allocator.dupe(signals_schema.FanInSymbol, buffer.items[0..kept]);
}

fn sameSite(left: signals_schema.SymbolFanIn, right: signals_schema.SymbolFanIn) bool {
    std.debug.assert(left.symbolName.len > 0);
    std.debug.assert(right.symbolName.len > 0);
    if (left.line != right.line) return false;
    if (!std.mem.eql(u8, left.symbolName, right.symbolName)) return false;
    return std.mem.eql(u8, left.file, right.file);
}

fn symbolLessThan(_: void, left: signals_schema.FanInSymbol, right: signals_schema.FanInSymbol) bool {
    std.debug.assert(left.symbol.line > 0);
    std.debug.assert(right.symbol.line > 0);
    if (left.symbol.callerFiles != right.symbol.callerFiles) return left.symbol.callerFiles > right.symbol.callerFiles;
    if (left.symbol.totalRefs != right.symbol.totalRefs) return left.symbol.totalRefs > right.symbol.totalRefs;
    if (left.symbol.line != right.symbol.line) return left.symbol.line < right.symbol.line;
    return std.mem.order(u8, left.symbol.symbolName, right.symbol.symbolName) == .lt;
}

fn signatureChangedAt(
    path: []const u8,
    start_line: u32,
    end_line: u32,
    function_deltas: []const FunctionDelta,
) bool {
    std.debug.assert(end_line >= start_line);
    for (function_deltas) |delta| {
        if (!delta.signatureChanged) continue;
        if (!std.mem.eql(u8, delta.path, path)) continue;
        if (delta.endLine < delta.startLine) continue;
        if (end_line < delta.startLine or start_line > delta.endLine) continue;
        return true;
    }
    return false;
}

fn overlapsFunction(
    path: []const u8,
    start_line: u32,
    end_line: u32,
    function_deltas: []const FunctionDelta,
) bool {
    std.debug.assert(end_line >= start_line);
    for (function_deltas) |delta| {
        if (!std.mem.eql(u8, delta.path, path)) continue;
        if (delta.endLine < delta.startLine) continue;
        if (end_line < delta.startLine or start_line > delta.endLine) continue;
        return true;
    }
    return false;
}

fn overlapsNewHunk(
    path: []const u8,
    start_line: u32,
    end_line: u32,
    changed_hunk_ranges: []const HunkRange,
) bool {
    std.debug.assert(end_line >= start_line);
    for (changed_hunk_ranges) |range| {
        if (!std.mem.eql(u8, range.path, path)) continue;
        if (overlapsSpan(start_line, end_line, range.newStart, range.newCount)) return true;
    }
    return false;
}

fn overlapsOldHunk(
    path: []const u8,
    start_line: u32,
    end_line: u32,
    changed_hunk_ranges: []const HunkRange,
) bool {
    std.debug.assert(end_line >= start_line);
    for (changed_hunk_ranges) |range| {
        if (!std.mem.eql(u8, range.path, path)) continue;
        if (overlapsSpan(start_line, end_line, range.oldStart, range.oldCount)) return true;
    }
    return false;
}

fn overlapsSpan(start_line: u32, end_line: u32, span_start: u32, span_count: u32) bool {
    std.debug.assert(end_line >= start_line);
    if (span_count == 0) return false;
    const span_end = span_start +| (span_count -| 1);
    return !(end_line < span_start or start_line > span_end);
}

fn definitionReplaced(
    base_nav: ?*const nav_index.Snapshot,
    path: []const u8,
    start_line: u32,
    end_line: u32,
    name: []const u8,
) bool {
    std.debug.assert(end_line >= start_line);
    std.debug.assert(name.len > 0);
    const nav = base_nav orelse return false;
    const file_id = nav.findFileId(path) orelse return false;
    for (nav.files[file_id].occurrences) |occurrence| {
        if (!occurrence.is_definition) continue;
        std.debug.assert(occurrence.symbol_id < nav.symbols.len);
        const symbol = nav.symbols[occurrence.symbol_id];
        if (symbol.external) continue;
        const def_file = symbol.def_file orelse continue;
        if (def_file != file_id) continue;
        const def_range = symbol.def_range orelse continue;
        const base_start = def_range.start_line +| 1;
        const base_end = def_range.end_line +| 1;
        if (base_end < base_start) continue;
        if (base_end < start_line or base_start > end_line) continue;
        return !std.mem.eql(u8, symbol.name, name);
    }
    return false;
}

fn headHasDefinition(
    head_nav: ?*const nav_index.Snapshot,
    path: []const u8,
    name: []const u8,
) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(name.len > 0);
    const nav = head_nav orelse return false;
    const file_id = nav.findFileId(path) orelse return false;
    for (nav.files[file_id].occurrences) |occurrence| {
        if (!occurrence.is_definition) continue;
        std.debug.assert(occurrence.symbol_id < nav.symbols.len);
        const symbol = nav.symbols[occurrence.symbol_id];
        if (std.mem.eql(u8, symbol.name, name)) return true;
    }
    return false;
}

fn basePath(diff_file: review_git.DiffFileSummary, path: []const u8) []const u8 {
    std.debug.assert(path.len > 0);
    if (diff_file.oldPath.len > 0) return diff_file.oldPath;
    return path;
}

fn diffPath(file: review_git.DiffFileSummary) []const u8 {
    std.debug.assert(file.oldPath.len <= review_schema.max_string_bytes);
    std.debug.assert(file.newPath.len <= review_schema.max_string_bytes);
    if (file.newPath.len > 0) return file.newPath;
    return file.oldPath;
}
