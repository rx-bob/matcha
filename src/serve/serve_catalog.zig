const std = @import("std");

const serve_routes = @import("serve_routes.zig");
pub const scan_ownership = @import("scan_ownership.zig");

pub const classify_prefix_bytes: usize = 64 * 1024;

pub const metadata_max_bytes: usize = 1024 * 1024;
pub const artifact_max_bytes: usize = 32 * 1024 * 1024;
pub const review_metadata_max_bytes: usize = artifact_max_bytes;

pub const plan_marker: []const u8 = "type=\"application/json\" id=\"plan-data\"";
pub const map_marker: []const u8 = "type=\"application/json\" id=\"map-data\"";
pub const review_marker: []const u8 = "type=\"application/json\" id=\"review-data\"";

pub const ArtifactKind = enum {
    plan,
    map,
    review,
};

pub const ArtifactMetadata = struct {
    title: ?[]const u8 = null,
    project: ?[]const u8 = null,
    status: ?[]const u8 = null,
    generated_at: ?[]const u8 = null,
    diagram_kind: ?[]const u8 = null,
    repo_root: ?[]const u8 = null,
    checkout_root: ?[]const u8 = null,
    review_head_sha: ?[]const u8 = null,
    review_base_sha: ?[]const u8 = null,
    review_language: ?[]const u8 = null,
    review_language_path: ?[]const u8 = null,
    pr_number: ?u32 = null,
    finding_count: ?u32 = null,
};

pub const CatalogEntry = struct {
    rel_path: []const u8,
    kind: ArtifactKind,
    size: u64,
    mtime: std.Io.Timestamp,
    metadata: ArtifactMetadata = .{},

    pub fn group(self: CatalogEntry) []const u8 {
        if (self.metadata.project) |project| {
            std.debug.assert(project.len <= std.math.maxInt(u32));
            if (project.len > 0) return project;
        }
        if (std.mem.indexOfScalar(u8, self.rel_path, '/')) |sep| {
            std.debug.assert(sep < self.rel_path.len);
            if (sep > 0) return self.rel_path[0..sep];
        }
        return "Ungrouped";
    }
};

pub const ScanWarning = scan_ownership.ScanWarning;

pub const ScanResult = struct {
    entries: []CatalogEntry,
    warnings: []ScanWarning,
};

pub const ScanError = error{
    OutOfMemory,
    AccessDenied,
    SystemBusy,
    Unexpected,
};

pub fn scan(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
) ScanError!ScanResult {
    std.debug.assert(root.len > 0);
    var root_dir = std.Io.Dir.openDirAbsolute(io, root, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.AccessDenied => return error.AccessDenied,
        error.SystemResources => return error.OutOfMemory,
        else => return error.Unexpected,
    };
    defer root_dir.close(io);

    var walker = std.Io.Dir.walkSelectively(root_dir, allocator) catch return error.OutOfMemory;
    defer walker.deinit();

    var entries: std.ArrayList(CatalogEntry) = .empty;
    errdefer freeEntryList(allocator, &entries);

    var warnings: std.ArrayList(ScanWarning) = .empty;
    errdefer freeWarningList(allocator, &warnings);
    std.debug.assert(entries.items.len == 0);
    std.debug.assert(warnings.items.len == 0);

    while (true) {
        const walker_entry = walker.next(io) catch |err| switch (err) {
            error.AccessDenied => continue,
            error.SystemResources => return error.SystemBusy,
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        } orelse break;

        if (isHidden(walker_entry.basename)) continue;

        if (walker_entry.kind == .sym_link) continue;

        if (walker_entry.kind == .directory) {
            walker.enter(io, walker_entry) catch continue;
            continue;
        }

        if (walker_entry.kind != .file) continue;

        try scanFileEntry(
            io,
            allocator,
            walker_entry.dir,
            walker_entry.basename,
            walker_entry.path,
            &entries,
            &warnings,
        );
    }

    return takeScanResult(allocator, &entries, &warnings);
}

fn freeEntryList(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(CatalogEntry),
) void {
    std.debug.assert(entries.items.len <= std.math.maxInt(u32));
    for (entries.items) |entry| {
        freeEntryMetadata(allocator, entry);
        allocator.free(entry.rel_path);
    }
    entries.deinit(allocator);
}

fn freeWarningList(
    allocator: std.mem.Allocator,
    warnings: *std.ArrayList(ScanWarning),
) void {
    std.debug.assert(warnings.items.len <= std.math.maxInt(u32));
    for (warnings.items) |warning| {
        allocator.free(warning.rel_path);
        allocator.free(warning.reason);
    }
    warnings.deinit(allocator);
}

fn takeScanResult(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(CatalogEntry),
    warnings: *std.ArrayList(ScanWarning),
) ScanError!ScanResult {
    const owned = scan_ownership.takeTwoSlices(
        allocator,
        entries,
        warnings,
        freeEntries,
    ) catch return error.OutOfMemory;
    std.debug.assert(owned.first.len <= std.math.maxInt(u32));
    std.debug.assert(owned.second.len <= std.math.maxInt(u32));
    return .{
        .entries = owned.first,
        .warnings = owned.second,
    };
}

fn scanFileEntry(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    basename: []const u8,
    path: []const u8,
    entries: *std.ArrayList(CatalogEntry),
    warnings: *std.ArrayList(ScanWarning),
) ScanError!void {
    std.debug.assert(basename.len > 0);
    std.debug.assert(path.len > 0);
    if (!std.ascii.endsWithIgnoreCase(basename, ".html")) return;

    const stat = dir.statFile(io, basename, .{
        .follow_symlinks = false,
    }) catch return;

    if (stat.kind != .file) return;

    var prefix_buffer: [classify_prefix_bytes]u8 = undefined;
    const prefix = dir.readFile(
        io,
        basename,
        &prefix_buffer,
    ) catch return;
    std.debug.assert(prefix.len <= prefix_buffer.len);
    const kind = classify(prefix) orelse return;

    const rel_path = allocator.dupe(u8, path) catch return error.OutOfMemory;

    var entry: CatalogEntry = .{
        .rel_path = rel_path,
        .kind = kind,
        .size = stat.size,
        .mtime = stat.mtime,
    };

    extractMetadata(
        io,
        allocator,
        dir,
        basename,
        prefix,
        kind,
        &entry,
        warnings,
        rel_path,
    ) catch |err| switch (err) {
        error.OutOfMemory => {
            freeEntryMetadata(allocator, entry);
            allocator.free(rel_path);
            return error.OutOfMemory;
        },
    };

    entries.append(allocator, entry) catch {
        freeEntryMetadata(allocator, entry);
        allocator.free(rel_path);
        return error.OutOfMemory;
    };
}

fn appendWarning(
    allocator: std.mem.Allocator,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
    reason: []const u8,
) !void {
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(reason.len > 0);
    std.debug.assert(warnings.items.len <= std.math.maxInt(u32));
    const rel_path_owned = allocator.dupe(u8, rel_path) catch return;
    errdefer allocator.free(rel_path_owned);
    const reason_owned = allocator.dupe(u8, reason) catch {
        allocator.free(rel_path_owned);
        return;
    };
    errdefer allocator.free(reason_owned);
    warnings.append(allocator, .{
        .rel_path = rel_path_owned,
        .reason = reason_owned,
    }) catch {
        allocator.free(reason_owned);
        allocator.free(rel_path_owned);
        return;
    };
}

fn extractMetadata(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    basename: []const u8,
    prefix: []const u8,
    kind: ArtifactKind,
    entry: *CatalogEntry,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
) !void {
    std.debug.assert(basename.len > 0);
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(basename.len <= std.math.maxInt(u32));
    const read = if (kind == .review)
        readReviewPrefixAlloc(allocator, io, dir, basename, prefix)
    else
        dir.readFileAlloc(io, basename, allocator, .limited(artifact_max_bytes));
    const file_bytes = read catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReviewMetadataTooLarge => {
            try appendWarning(allocator, warnings, rel_path, "oversized embedded metadata");
            return;
        },
        else => {
            try appendWarning(allocator, warnings, rel_path, "cannot read artifact for metadata");
            return;
        },
    };
    defer allocator.free(file_bytes);

    const script_tag = findArtifactScriptTag(file_bytes, kind) orelse {
        try appendWarning(allocator, warnings, rel_path, "embedded marker not found");
        return;
    };

    const tag_close = script_tag.tag_close;
    const json_start = tag_close + 1;
    std.debug.assert(tag_close < file_bytes.len);
    std.debug.assert(json_start <= file_bytes.len);

    const script_close = std.mem.indexOfPos(u8, file_bytes, json_start, "</script>") orelse {
        try appendWarning(allocator, warnings, rel_path, "missing closing script tag");
        return;
    };
    const json_raw = std.mem.trim(u8, file_bytes[json_start..script_close], " \t\r\n");

    if (json_raw.len == 0) {
        try appendWarning(allocator, warnings, rel_path, "empty embedded metadata");
        return;
    }

    const metadata_limit = if (kind == .review) review_metadata_max_bytes else metadata_max_bytes;
    if (json_raw.len > metadata_limit) {
        try appendWarning(allocator, warnings, rel_path, "oversized embedded metadata");
        return;
    }

    const json_decoded = if (kind == .review) json_raw else try decodeScriptSafeJson(allocator, json_raw);
    defer if (kind != .review) allocator.free(json_decoded);

    parseMetadata(
        allocator,
        json_decoded,
        kind,
        entry,
        warnings,
        rel_path,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (kind == .review) {
        try parseReviewInternals(allocator, json_decoded, entry);
    }
}

fn readReviewPrefixAlloc(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, basename: []const u8, prefix: []const u8) ![]u8 {
    const marker = findArtifactScriptTag(prefix, .review) orelse return allocator.dupe(u8, prefix);
    const json_start = marker.tag_close + 1;
    const script_end = "</script>";
    if (std.mem.indexOfPos(u8, prefix, json_start, script_end)) |end|
        return allocator.dupe(u8, prefix[0 .. end + script_end.len]);

    const file = try dir.openFile(io, basename, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    var contents: std.ArrayList(u8) = .empty;
    defer contents.deinit(allocator);
    try contents.appendSlice(allocator, prefix);

    var buffer: [32 * 1024]u8 = undefined;
    const max_prefix_bytes = json_start + review_metadata_max_bytes + script_end.len;
    while (contents.items.len < max_prefix_bytes) {
        const offset = contents.items.len;
        const search_from = @max(json_start, offset -| (script_end.len - 1));
        const read_size = @min(buffer.len, max_prefix_bytes - offset);
        const length = try file.readPositionalAll(io, buffer[0..read_size], offset);
        if (length == 0) return contents.toOwnedSlice(allocator);
        try contents.appendSlice(allocator, buffer[0..length]);
        if (std.mem.indexOfPos(u8, contents.items, search_from, script_end)) |end| {
            contents.shrinkRetainingCapacity(end + script_end.len);
            return contents.toOwnedSlice(allocator);
        }
    }
    return error.ReviewMetadataTooLarge;
}

fn parseReviewInternals(
    allocator: std.mem.Allocator,
    json: []const u8,
    entry: *CatalogEntry,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const Probe = struct {
        source: ?struct {
            repoRoot: ?[]const u8 = null,
            checkoutRoot: ?[]const u8 = null,
            headSha: ?[]const u8 = null,
            baseSha: ?[]const u8 = null,
            prNumber: ?u32 = null,
        } = null,
        diff: ?struct {
            files: ?[]struct {
                newPath: ?[]const u8 = null,
                oldPath: ?[]const u8 = null,
            } = null,
        } = null,
        reviews: ?[]struct {
            findings: ?[]struct {
                id: ?[]const u8 = null,
            } = null,
        } = null,
    };
    const probe = std.json.parseFromSliceLeaky(Probe, arena.allocator(), json, .{
        .allocate = .alloc_if_needed,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (probe.source) |source| {
        if (source.repoRoot) |root| {
            if (std.fs.path.isAbsolute(root) and std.mem.indexOfScalar(u8, root, 0) == null and !hasParentComponent(root)) {
                entry.metadata.repo_root = try allocator.dupe(u8, root);
            }
        }
        if (source.checkoutRoot) |root| {
            if (std.fs.path.isAbsolute(root) and std.mem.indexOfScalar(u8, root, 0) == null and !hasParentComponent(root)) {
                entry.metadata.checkout_root = try allocator.dupe(u8, root);
            }
        }
        if (source.headSha) |sha| entry.metadata.review_head_sha = try allocator.dupe(u8, sha);
        if (source.baseSha) |sha| entry.metadata.review_base_sha = try allocator.dupe(u8, sha);
        entry.metadata.pr_number = source.prNumber;
    }
    const files = if (probe.diff) |diff| diff.files orelse &.{} else &.{};
    var counts = [_]usize{ 0, 0, 0 };
    var paths = [_]?[]const u8{ null, null, null };
    for (files) |file| {
        const path_value = if (file.newPath) |new| if (new.len > 0) new else file.oldPath orelse continue else file.oldPath orelse continue;
        serve_routes.validateRelativePath(path_value) catch continue;
        if (!std.unicode.utf8ValidateSlice(path_value)) continue;
        const index: ?usize = if (std.ascii.endsWithIgnoreCase(path_value, ".java")) 0 else if (std.ascii.endsWithIgnoreCase(path_value, ".rb")) 1 else if (std.ascii.endsWithIgnoreCase(path_value, ".zig")) 2 else null;
        if (index) |i| {
            counts[i] += 1;
            if (paths[i] == null) paths[i] = path_value;
        }
    }
    var best: ?usize = null;
    for (counts, 0..) |count, i| {
        if (count > 0 and (best == null or count > counts[best.?])) best = i;
    }
    if (best) |i| {
        const languages = [_][]const u8{ "java", "ruby", "zig" };
        const language = languages[i];
        entry.metadata.review_language = try allocator.dupe(u8, language);
        entry.metadata.review_language_path = try allocator.dupe(u8, paths[i].?);
    }
    var total_findings: u32 = 0;
    if (probe.reviews) |reviews| for (reviews) |review| {
        const amount = if (review.findings) |findings| findings.len else 0;
        total_findings = std.math.add(u32, total_findings, @intCast(amount)) catch return;
    };
    entry.metadata.finding_count = total_findings;
}

fn hasParentComponent(path: []const u8) bool {
    var components = std.mem.splitScalar(u8, path, std.fs.path.sep);
    while (components.next()) |component| if (std.mem.eql(u8, component, "..")) return true;
    return false;
}

pub fn decodeScriptSafeJson(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        std.debug.assert(i < input.len);
        if (i + 6 <= input.len and
            input[i] == '\\' and input[i + 1] == 'u' and
            std.ascii.eqlIgnoreCase(input[i + 2 .. i + 6], "003c"))
        {
            try out.append(allocator, '<');
            i += 6;
            continue;
        }
        if (i + 6 <= input.len and
            input[i] == '\\' and input[i + 1] == 'u' and
            std.ascii.eqlIgnoreCase(input[i + 2 .. i + 6], "003e"))
        {
            try out.append(allocator, '>');
            i += 6;
            continue;
        }
        try out.append(allocator, input[i]);
        i += 1;
    }

    std.debug.assert(out.items.len <= input.len);
    return out.toOwnedSlice(allocator);
}

fn parseMetadata(
    allocator: std.mem.Allocator,
    json: []const u8,
    kind: ArtifactKind,
    entry: *CatalogEntry,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
) !void {
    std.debug.assert(json.len <= std.math.maxInt(u32));
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(json.len > 0);
    var scanner = std.json.Scanner.initCompleteInput(allocator, json);
    defer scanner.deinit();

    if (!try expectMetadataObject(allocator, &scanner, warnings, rel_path)) return;
    try parseMetadataMembers(allocator, kind, entry, &scanner, warnings, rel_path);
    try ensureMetadataTitle(allocator, entry, rel_path);
}

fn expectMetadataObject(
    allocator: std.mem.Allocator,
    scanner: *std.json.Scanner,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
) !bool {
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(warnings.items.len <= std.math.maxInt(u32));
    const first = scanner.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
            return false;
        },
    };
    if (first != .object_begin) {
        try appendWarning(allocator, warnings, rel_path, "embedded metadata is not a json object");
        return false;
    }
    std.debug.assert(first == .object_begin);
    return true;
}

fn parseMetadataMembers(
    allocator: std.mem.Allocator,
    kind: ArtifactKind,
    entry: *CatalogEntry,
    scanner: *std.json.Scanner,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
) !void {
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(warnings.items.len <= std.math.maxInt(u32));
    while (true) {
        const key_token = scanner.nextAlloc(allocator, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
                return;
            },
        };
        switch (key_token) {
            .object_end => break,
            .end_of_document => break,
            .string => |key_slice| {
                try handleMetadataKey(
                    allocator,
                    key_slice,
                    kind,
                    entry,
                    scanner,
                    warnings,
                    rel_path,
                );
            },
            .allocated_string => |key_owned| {
                defer allocator.free(key_owned);
                try handleMetadataKey(
                    allocator,
                    key_owned,
                    kind,
                    entry,
                    scanner,
                    warnings,
                    rel_path,
                );
            },
            else => {
                scanner.skipValue() catch {
                    try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
                    return;
                };
            },
        }
    }
}

fn ensureMetadataTitle(
    allocator: std.mem.Allocator,
    entry: *CatalogEntry,
    rel_path: []const u8,
) !void {
    std.debug.assert(rel_path.len > 0);
    if (entry.metadata.title != null and entry.metadata.title.?.len > 0) return;
    const basename = std.fs.path.basename(rel_path);
    const extension = std.fs.path.extension(basename);
    std.debug.assert(extension.len <= basename.len);
    std.debug.assert(basename.len > 0);
    const stem = basename[0 .. basename.len - extension.len];
    std.debug.assert(stem.len <= basename.len);
    entry.metadata.title = allocator.dupe(u8, stem) catch return error.OutOfMemory;
}

fn handleMetadataKey(
    allocator: std.mem.Allocator,
    key: []const u8,
    kind: ArtifactKind,
    entry: *CatalogEntry,
    scanner: *std.json.Scanner,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
) !void {
    std.debug.assert(key.len > 0);
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(key.len <= std.math.maxInt(u32));
    const wants = std.mem.eql(u8, key, "title") or
        std.mem.eql(u8, key, "project") or
        std.mem.eql(u8, key, "status") or
        std.mem.eql(u8, key, "generatedAt") or
        (kind == .map and std.mem.eql(u8, key, "diagramKind"));

    if (!wants) {
        scanner.skipValue() catch {
            try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
            return error.Unexpected;
        };
        return;
    }

    const value_token = scanner.nextAlloc(allocator, .alloc_if_needed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
            return error.Unexpected;
        },
    };
    defer switch (value_token) {
        .allocated_string => |owned| allocator.free(owned),
        else => {},
    };

    const value_slice: ?[]const u8 = switch (value_token) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => null,
    };
    if (value_slice == null) {
        return;
    }
    const value = value_slice.?;

    const dup = allocator.dupe(u8, value) catch return error.OutOfMemory;
    std.debug.assert(dup.len == value.len);

    if (std.mem.eql(u8, key, "title")) {
        if (entry.metadata.title) |old| allocator.free(old);
        entry.metadata.title = dup;
    } else if (std.mem.eql(u8, key, "project")) {
        if (entry.metadata.project) |old| allocator.free(old);
        entry.metadata.project = dup;
    } else if (std.mem.eql(u8, key, "status")) {
        if (entry.metadata.status) |old| allocator.free(old);
        entry.metadata.status = dup;
    } else if (std.mem.eql(u8, key, "generatedAt")) {
        if (entry.metadata.generated_at) |old| allocator.free(old);
        entry.metadata.generated_at = dup;
    } else if (kind == .map and std.mem.eql(u8, key, "diagramKind")) {
        if (entry.metadata.diagram_kind) |old| allocator.free(old);
        entry.metadata.diagram_kind = dup;
    } else {
        allocator.free(dup);
    }
}

const ScriptTag = struct {
    kind: ArtifactKind,
    tag_close: usize,
};

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == ':' or ch == '.';
}

fn skipWhitespace(input: []const u8, i: *usize) void {
    std.debug.assert(i.* <= input.len);
    std.debug.assert(input.len <= std.math.maxInt(u32));
    while (i.* < input.len and std.ascii.isWhitespace(input[i.*])) i.* += 1;
    std.debug.assert(i.* <= input.len);
}

const ScriptAttributes = struct {
    kind: ArtifactKind,
    type_seen: bool,
    type_is_json: bool,
};

fn parseScriptTag(input: []const u8, script_start: usize) ?ScriptTag {
    std.debug.assert(script_start <= input.len);
    std.debug.assert(input.len <= std.math.maxInt(u32));
    if (script_start + 7 > input.len) return null;
    if (!std.ascii.eqlIgnoreCase(input[script_start .. script_start + 7], "<script")) return null;
    std.debug.assert(script_start + 7 <= input.len);

    if (script_start + 7 < input.len and
        !std.ascii.isWhitespace(input[script_start + 7]) and
        input[script_start + 7] != '>' and
        input[script_start + 7] != '/')
    {
        return null;
    }

    const tag_end = findTagEnd(input, script_start + 7) orelse return null;
    std.debug.assert(tag_end < input.len);

    const attributes = parseScriptAttributes(input, script_start + 7, tag_end) orelse return null;
    if (attributes.type_seen and !attributes.type_is_json) return null;
    if (!hasScriptJsonContent(input, tag_end)) return null;

    return ScriptTag{ .kind = attributes.kind, .tag_close = tag_end };
}

fn findTagEnd(input: []const u8, start: usize) ?usize {
    std.debug.assert(start <= input.len);
    std.debug.assert(input.len <= std.math.maxInt(u32));
    var tag_end = start;
    var in_single = false;
    var in_double = false;
    while (tag_end < input.len) : (tag_end += 1) {
        const ch = input[tag_end];
        std.debug.assert(tag_end < input.len);
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (in_double) {
            if (ch == '"') in_double = false;
            continue;
        }
        if (ch == '\'') {
            in_single = true;
            continue;
        }
        if (ch == '"') {
            in_double = true;
            continue;
        }
        if (ch == '>') break;
    }
    if (tag_end >= input.len) return null;
    std.debug.assert(tag_end < input.len);
    std.debug.assert(input[tag_end] == '>');
    return tag_end;
}

fn scanAttributeValue(input: []const u8, tag_end: usize, i: *usize) ?[]const u8 {
    std.debug.assert(i.* <= tag_end);
    std.debug.assert(tag_end < input.len);
    if (i.* >= tag_end) return null;

    if (input[i.*] == '\'' or input[i.*] == '"') {
        const quote = input[i.*];
        i.* += 1;
        const value_start = i.*;
        while (i.* < tag_end and input[i.*] != quote) i.* += 1;
        const value = input[value_start..i.*];
        if (i.* < tag_end) i.* += 1;
        std.debug.assert(value.len <= input.len);
        return value;
    }

    const value_start = i.*;
    while (i.* < tag_end and !std.ascii.isWhitespace(input[i.*])) i.* += 1;
    const value = input[value_start..i.*];
    std.debug.assert(value.len <= input.len);
    return value;
}

fn parseScriptAttributes(input: []const u8, start: usize, tag_end: usize) ?ScriptAttributes {
    std.debug.assert(start <= tag_end);
    std.debug.assert(tag_end < input.len);
    std.debug.assert(input.len <= std.math.maxInt(u32));
    var i = start;
    var kind: ?ArtifactKind = null;
    var type_seen = false;
    var type_is_json = false;

    while (i < tag_end) {
        skipWhitespace(input, &i);
        if (i >= tag_end or input[i] == '/' or input[i] == '>') break;

        const name_start = i;
        while (i < tag_end and isNameChar(input[i])) i += 1;
        const name = input[name_start..i];
        if (name.len == 0) {
            i += 1;
            continue;
        }

        skipWhitespace(input, &i);
        var value: ?[]const u8 = null;
        if (i < tag_end and input[i] == '=') {
            i += 1;
            skipWhitespace(input, &i);
            value = scanAttributeValue(input, tag_end, &i) orelse break;
        }

        if (std.ascii.eqlIgnoreCase(name, "id")) {
            if (value) |id_value| {
                if (std.ascii.eqlIgnoreCase(id_value, "plan-data")) kind = .plan;
                if (std.ascii.eqlIgnoreCase(id_value, "map-data")) kind = .map;
                if (std.ascii.eqlIgnoreCase(id_value, "review-data")) kind = .review;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "type")) {
            type_seen = true;
            if (value) |type_value| {
                type_is_json = std.ascii.eqlIgnoreCase(type_value, "application/json");
            }
        }
    }

    if (kind == null) return null;
    std.debug.assert(i <= tag_end);
    return ScriptAttributes{
        .kind = kind.?,
        .type_seen = type_seen,
        .type_is_json = type_is_json,
    };
}

fn hasScriptJsonContent(input: []const u8, tag_end: usize) bool {
    std.debug.assert(tag_end < input.len);
    std.debug.assert(input[tag_end] == '>');
    var content_start = tag_end + 1;
    while (content_start < input.len and
        std.ascii.isWhitespace(input[content_start])) : (content_start += 1)
    {}
    if (content_start >= input.len) return false;
    std.debug.assert(content_start < input.len);
    return input[content_start] == '{' or input[content_start] == '[';
}

fn findArtifactScriptTag(input: []const u8, target_kind: ?ArtifactKind) ?ScriptTag {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    var cursor: usize = 0;
    while (cursor < input.len) {
        const rel = std.mem.indexOf(u8, input[cursor..], "<") orelse return null;
        const script_start = cursor + rel;
        std.debug.assert(script_start < input.len);
        const tag = parseScriptTag(input, script_start) orelse {
            cursor = script_start + 1;
            continue;
        };
        std.debug.assert(tag.tag_close < input.len);
        if (target_kind == null or tag.kind == target_kind.?) return tag;
        cursor = tag.tag_close + 1;
    }
    return null;
}

pub fn classify(prefix: []const u8) ?ArtifactKind {
    std.debug.assert(prefix.len <= std.math.maxInt(u32));
    return (findArtifactScriptTag(prefix, null) orelse return null).kind;
}

fn isHidden(name: []const u8) bool {
    std.debug.assert(name.len <= std.math.maxInt(u32));
    return name.len > 0 and name[0] == '.';
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []CatalogEntry) void {
    std.debug.assert(entries.len <= std.math.maxInt(u32));
    for (entries) |entry| {
        freeEntryMetadata(allocator, entry);
        allocator.free(entry.rel_path);
    }
    allocator.free(entries);
}

pub fn freeScanResult(allocator: std.mem.Allocator, result: ScanResult) void {
    std.debug.assert(result.entries.len <= std.math.maxInt(u32));
    std.debug.assert(result.warnings.len <= std.math.maxInt(u32));
    freeEntries(allocator, result.entries);
    for (result.warnings) |warning| {
        allocator.free(warning.rel_path);
        allocator.free(warning.reason);
    }
    allocator.free(result.warnings);
}

pub fn freeEntryMetadata(allocator: std.mem.Allocator, entry: CatalogEntry) void {
    std.debug.assert(entry.rel_path.len <= std.math.maxInt(u32));
    if (entry.metadata.title) |s| allocator.free(s);
    if (entry.metadata.project) |s| allocator.free(s);
    if (entry.metadata.status) |s| allocator.free(s);
    if (entry.metadata.generated_at) |s| allocator.free(s);
    if (entry.metadata.diagram_kind) |s| allocator.free(s);
    if (entry.metadata.repo_root) |s| allocator.free(s);
    if (entry.metadata.checkout_root) |s| allocator.free(s);
    if (entry.metadata.review_head_sha) |s| allocator.free(s);
    if (entry.metadata.review_base_sha) |s| allocator.free(s);
    if (entry.metadata.review_language) |s| allocator.free(s);
    if (entry.metadata.review_language_path) |s| allocator.free(s);
}

pub const Catalog = struct {
    entries: []CatalogEntry,
    warnings: []ScanWarning,

    pub fn deinit(self: *Catalog, allocator: std.mem.Allocator) void {
        std.debug.assert(self.entries.len <= std.math.maxInt(u32));
        std.debug.assert(self.warnings.len <= std.math.maxInt(u32));
        freeEntries(allocator, self.entries);
        for (self.warnings) |warning| {
            allocator.free(warning.rel_path);
            allocator.free(warning.reason);
        }
        allocator.free(self.warnings);
        allocator.destroy(self);
    }

    pub fn findEntry(self: *const Catalog, rel_path: []const u8) ?CatalogEntry {
        std.debug.assert(self.entries.len <= std.math.maxInt(u32));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.rel_path, rel_path)) return entry;
        }
        return null;
    }
};

fn entryLessThan(_: void, a: CatalogEntry, b: CatalogEntry) bool {
    std.debug.assert(a.rel_path.len <= std.math.maxInt(u32));
    std.debug.assert(b.rel_path.len <= std.math.maxInt(u32));
    const ga = a.group();
    const gb = b.group();
    switch (std.mem.order(u8, ga, gb)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    return std.mem.lessThan(u8, a.rel_path, b.rel_path);
}

fn warningLessThan(_: void, a: ScanWarning, b: ScanWarning) bool {
    std.debug.assert(a.rel_path.len <= std.math.maxInt(u32));
    std.debug.assert(b.reason.len <= std.math.maxInt(u32));
    switch (std.mem.order(u8, a.rel_path, b.rel_path)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return std.mem.lessThan(u8, a.reason, b.reason);
}

pub fn buildCatalog(
    allocator: std.mem.Allocator,
    result: ScanResult,
) error{OutOfMemory}!*Catalog {
    std.debug.assert(result.entries.len <= std.math.maxInt(u32));
    std.debug.assert(result.warnings.len <= std.math.maxInt(u32));
    std.mem.sort(CatalogEntry, result.entries, {}, entryLessThan);
    std.mem.sort(ScanWarning, result.warnings, {}, warningLessThan);

    const catalog = allocator.create(Catalog) catch {
        freeScanResult(allocator, result);
        return error.OutOfMemory;
    };
    catalog.* = .{
        .entries = result.entries,
        .warnings = result.warnings,
    };
    std.debug.assert(catalog.entries.len == result.entries.len);
    return catalog;
}

pub fn writeCatalogJson(
    writer: *std.Io.Writer,
    catalog: *const Catalog,
) std.Io.Writer.Error!void {
    std.debug.assert(catalog.entries.len <= std.math.maxInt(u32));
    std.debug.assert(catalog.warnings.len <= std.math.maxInt(u32));
    try writer.writeAll("{\"projects\":[");
    try writeProjectGroups(writer, catalog.entries);
    try writer.writeAll("],\"warnings\":[");
    try writeWarningsJson(writer, catalog.warnings);
    try writer.writeAll("]}");
}

fn writeProjectGroups(
    writer: *std.Io.Writer,
    entries: []const CatalogEntry,
) std.Io.Writer.Error!void {
    std.debug.assert(entries.len <= std.math.maxInt(u32));
    if (entries.len == 0) {
        try writer.writeAll("{\"name\":\"Ungrouped\",\"artifacts\":[]}");
        return;
    }

    var first_project = true;
    var i: usize = 0;
    while (i < entries.len) {
        std.debug.assert(i < entries.len);
        const group_name = entries[i].group();
        std.debug.assert(group_name.len > 0);
        if (!first_project) try writer.writeAll(",");
        first_project = false;
        try writeProjectGroup(writer, entries, &i, group_name);
    }
    std.debug.assert(i == entries.len);
}

fn writeProjectGroup(
    writer: *std.Io.Writer,
    entries: []const CatalogEntry,
    cursor: *usize,
    group_name: []const u8,
) std.Io.Writer.Error!void {
    std.debug.assert(cursor.* < entries.len);
    std.debug.assert(group_name.len > 0);
    var i = cursor.*;
    try writer.writeAll("{\"name\":");
    try appendJsonStringJson(writer, group_name);
    try writer.writeAll(",\"artifacts\":[");

    var first_artifact = true;
    while (i < entries.len and std.mem.eql(u8, entries[i].group(), group_name)) {
        std.debug.assert(i < entries.len);
        if (!first_artifact) try writer.writeAll(",");
        first_artifact = false;
        try writeArtifactJson(writer, entries[i], group_name);
        i += 1;
    }

    cursor.* = i;
    std.debug.assert(cursor.* <= entries.len);
    try writer.writeAll("]}");
}

fn writeWarningsJson(
    writer: *std.Io.Writer,
    warnings: []const ScanWarning,
) std.Io.Writer.Error!void {
    std.debug.assert(warnings.len <= std.math.maxInt(u32));
    for (warnings, 0..) |warning, w| {
        std.debug.assert(w < warnings.len);
        if (w > 0) try writer.writeAll(",");
        try writer.writeAll("{\"relPath\":");
        try appendJsonStringJson(writer, warning.rel_path);
        try writer.writeAll(",\"reason\":");
        try appendJsonStringJson(writer, warning.reason);
        try writer.writeAll("}");
    }
}

fn writeArtifactJson(
    writer: *std.Io.Writer,
    entry: CatalogEntry,
    group_name: []const u8,
) std.Io.Writer.Error!void {
    std.debug.assert(entry.rel_path.len > 0);
    std.debug.assert(group_name.len > 0);
    try writer.writeAll("{\"relPath\":");
    try appendJsonStringJson(writer, entry.rel_path);
    try writer.writeAll(",\"url\":");
    try writer.writeByte('"');
    try serve_routes.writeArtifactUrl(writer, entry.rel_path);
    try writer.writeByte('"');
    try writer.writeAll(",\"kind\":");
    try appendJsonStringJson(writer, switch (entry.kind) {
        .plan => "plan",
        .map => "map",
        .review => "review",
    });
    try writer.writeAll(",\"group\":");
    try appendJsonStringJson(writer, group_name);
    try writer.writeAll(",\"size\":");
    try writer.printInt(entry.size, 10, .lower, .{});
    try writer.writeAll(",\"mtime\":");
    try writer.printInt(entry.mtime.nanoseconds, 10, .lower, .{});
    try writeEntryMetadataJson(writer, entry.metadata);
    try writer.writeAll("}");
}

fn writeEntryMetadataJson(
    writer: *std.Io.Writer,
    metadata: ArtifactMetadata,
) std.Io.Writer.Error!void {
    if (metadata.title) |s| {
        try writer.writeAll(",\"title\":");
        try appendJsonStringJson(writer, s);
    }
    if (metadata.project) |s| {
        try writer.writeAll(",\"project\":");
        try appendJsonStringJson(writer, s);
    }
    if (metadata.status) |s| {
        try writer.writeAll(",\"status\":");
        try appendJsonStringJson(writer, s);
    }
    if (metadata.generated_at) |s| {
        try writer.writeAll(",\"generatedAt\":");
        try appendJsonStringJson(writer, s);
    }
    if (metadata.diagram_kind) |s| {
        try writer.writeAll(",\"diagramKind\":");
        try appendJsonStringJson(writer, s);
    }
    if (metadata.pr_number) |number| {
        try writer.writeAll(",\"prNumber\":");
        try writer.printInt(number, 10, .lower, .{});
    }
    if (metadata.finding_count) |count| {
        try writer.writeAll(",\"findingCount\":");
        try writer.printInt(count, 10, .lower, .{});
    }
}

fn appendJsonStringJson(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(s.len <= std.math.maxInt(u32));
    try writer.writeByte('"');
    for (s) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0x08 => try writer.writeAll("\\b"),
        0x0c => try writer.writeAll("\\f"),
        0x00...0x07, 0x0b, 0x0e...0x1f => {
            const hex = "0123456789abcdef";
            try writer.writeAll("\\u00");
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 0x0f]);
        },
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

pub fn catalogJsonAlloc(
    allocator: std.mem.Allocator,
    catalog: *const Catalog,
) error{OutOfMemory}![]u8 {
    std.debug.assert(catalog.entries.len <= std.math.maxInt(u32));
    var list: std.ArrayList(u8) = .empty;
    var allocating = std.Io.Writer.Allocating.fromArrayList(allocator, &list);
    errdefer allocating.deinit();
    writeCatalogJson(&allocating.writer, catalog) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    allocating.writer.flush() catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    var out = allocating.toArrayList();
    errdefer out.deinit(allocator);
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

pub const ScanFn = *const fn (
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
) ScanError!ScanResult;

pub const Scanner = struct {
    io: std.Io,
    root: []const u8,
    interval_seconds: u32,
    scan_fn: ScanFn,

    mutex: std.Io.Mutex = .init,
    wake_event: std.Io.Event = .unset,
    shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    current: ?*Catalog = null,
    last_scan_failed: bool = false,
    thread: ?std.Thread = null,

    stderr: ?*std.Io.Writer = null,
    prev_warnings: []ScanWarning = &.{},
    prev_scan_failed: bool = false,

    pub fn init(
        io: std.Io,
        root: []const u8,
        interval_seconds: u32,
        scan_fn: ScanFn,
    ) Scanner {
        std.debug.assert(root.len <= std.math.maxInt(u32));
        std.debug.assert(interval_seconds > 0);
        return .{
            .io = io,
            .root = root,
            .interval_seconds = interval_seconds,
            .scan_fn = scan_fn,
        };
    }

    pub fn enableDiagnostics(self: *Scanner, stderr: *std.Io.Writer) void {
        self.stderr = stderr;
    }

    pub fn initialScan(self: *Scanner, allocator: std.mem.Allocator) void {
        std.debug.assert(self.root.len > 0);
        self.runScan(allocator);
    }

    pub fn start(self: *Scanner, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.thread == null);
        self.thread = try std.Thread.spawn(.{}, worker, .{ self, allocator });
    }

    pub fn stop(self: *Scanner, allocator: std.mem.Allocator) void {
        self.shutdown.store(true, .release);
        std.debug.assert(self.shutdown.load(.acquire));
        self.wake_event.set(self.io);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        std.debug.assert(self.thread == null);
        if (self.current) |catalog| {
            catalog.deinit(allocator);
            self.current = null;
        }
        self.freePrevWarnings(allocator);
    }

    fn freePrevWarnings(self: *Scanner, allocator: std.mem.Allocator) void {
        std.debug.assert(self.prev_warnings.len <= std.math.maxInt(u32));
        if (self.prev_warnings.len > 0) scan_ownership.freeWarnings(allocator, self.prev_warnings);
        self.prev_warnings = &.{};
        std.debug.assert(self.prev_warnings.len == 0);
    }

    pub fn runScan(self: *Scanner, allocator: std.mem.Allocator) void {
        std.debug.assert(self.root.len > 0);
        const result = self.scan_fn(self.io, allocator, self.root) catch |err| {
            self.mutex.lockUncancelable(self.io);
            self.last_scan_failed = true;
            self.mutex.unlock(self.io);
            self.reportScanFailure(allocator, err);
            return;
        };
        const new_catalog = buildCatalog(allocator, result) catch |err| {
            self.mutex.lockUncancelable(self.io);
            self.last_scan_failed = true;
            self.mutex.unlock(self.io);
            self.reportScanFailure(allocator, err);
            return;
        };

        self.mutex.lockUncancelable(self.io);
        const old = self.current;
        self.current = new_catalog;
        self.last_scan_failed = false;
        std.debug.assert(self.current == new_catalog);
        self.mutex.unlock(self.io);

        if (old) |c| c.deinit(allocator);

        self.reportScanSuccess(allocator, new_catalog);
    }

    fn reportScanFailure(self: *Scanner, allocator: std.mem.Allocator, err: anyerror) void {
        if (self.prev_scan_failed) return;
        std.debug.assert(!self.prev_scan_failed);
        self.prev_scan_failed = true;
        self.freePrevWarnings(allocator);
        if (self.stderr) |w| {
            w.print("matcha serve: scan failed: {s}\n", .{@errorName(err)}) catch {};
        }
    }

    fn reportScanSuccess(
        self: *Scanner,
        allocator: std.mem.Allocator,
        catalog: *const Catalog,
    ) void {
        std.debug.assert(catalog.entries.len <= std.math.maxInt(u32));
        if (self.prev_scan_failed) {
            if (self.stderr) |w| {
                w.writeAll("matcha serve: scan recovered\n") catch {};
            }
        }
        self.prev_scan_failed = false;

        if (self.stderr) |w| {
            std.debug.assert(catalog.warnings.len <= std.math.maxInt(u32));
            for (catalog.warnings) |warning| {
                if (!warningPresent(self.prev_warnings, warning)) {
                    w.print(
                        "matcha serve: warning: {s}: {s}\n",
                        .{ warning.rel_path, warning.reason },
                    ) catch {};
                }
            }
        }

        self.freePrevWarnings(allocator);
        if (catalog.warnings.len == 0) {
            self.prev_warnings = &.{};
            return;
        }
        self.prev_warnings = scan_ownership.duplicateWarnings(
            allocator,
            catalog.warnings,
        ) catch &.{};
    }

    pub fn snapshotLock(self: *Scanner) SnapshotGuard {
        std.debug.assert(self.root.len > 0);
        self.mutex.lockUncancelable(self.io);
        return .{ .scanner = self, .catalog = self.current };
    }

    fn worker(self: *Scanner, allocator: std.mem.Allocator) void {
        std.debug.assert(self.interval_seconds > 0);
        while (true) {
            if (self.shutdown.load(.acquire)) return;
            const duration = std.Io.Clock.Duration{
                .raw = std.Io.Duration.fromSeconds(@intCast(self.interval_seconds)),
                .clock = .awake,
            };
            self.wake_event.waitTimeout(self.io, .{ .duration = duration }) catch {};
            self.wake_event.reset();
            if (self.shutdown.load(.acquire)) return;
            self.runScan(allocator);
        }
    }
};

fn warningPresent(prev: []const ScanWarning, warning: ScanWarning) bool {
    std.debug.assert(warning.rel_path.len <= std.math.maxInt(u32));
    for (prev) |p| {
        if (std.mem.eql(u8, p.rel_path, warning.rel_path) and
            std.mem.eql(u8, p.reason, warning.reason))
        {
            return true;
        }
    }
    return false;
}

pub const SnapshotGuard = struct {
    scanner: *Scanner,
    catalog: ?*Catalog,

    pub fn get(self: SnapshotGuard) ?*Catalog {
        if (self.catalog) |catalog| {
            std.debug.assert(catalog.entries.len <= std.math.maxInt(u32));
        }
        return self.catalog;
    }

    pub fn release(self: *SnapshotGuard) void {
        self.scanner.mutex.unlock(self.scanner.io);
    }
};
