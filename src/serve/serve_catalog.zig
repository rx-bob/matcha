const std = @import("std");

const serve_routes = @import("serve_routes.zig");
const scan_ownership = @import("scan_ownership.zig");

pub const classify_prefix_bytes: usize = 64 * 1024;

pub const metadata_max_bytes: usize = 1024 * 1024;

pub const plan_marker: []const u8 = "type=\"application/json\" id=\"plan-data\"";
pub const map_marker: []const u8 = "type=\"application/json\" id=\"map-data\"";

pub const ArtifactKind = enum {
    plan,
    map,
};

pub const ArtifactMetadata = struct {
    title: ?[]const u8 = null,
    project: ?[]const u8 = null,
    status: ?[]const u8 = null,
    generated_at: ?[]const u8 = null,
    diagram_kind: ?[]const u8 = null,
};

pub const CatalogEntry = struct {
    rel_path: []const u8,
    kind: ArtifactKind,
    size: u64,
    mtime: std.Io.Timestamp,
    metadata: ArtifactMetadata = .{},

    pub fn group(self: CatalogEntry) []const u8 {
        if (self.metadata.project) |project| {
            if (project.len > 0) return project;
        }
        if (std.mem.indexOfScalar(u8, self.rel_path, '/')) |sep| {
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
    errdefer {
        for (entries.items) |entry| {
            freeEntryMetadata(allocator, entry);
            allocator.free(entry.rel_path);
        }
        entries.deinit(allocator);
    }

    var warnings: std.ArrayList(ScanWarning) = .empty;
    errdefer {
        for (warnings.items) |warning| {
            allocator.free(warning.rel_path);
            allocator.free(warning.reason);
        }
        warnings.deinit(allocator);
    }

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

        if (!std.ascii.endsWithIgnoreCase(walker_entry.basename, ".html")) continue;

        const stat = walker_entry.dir.statFile(io, walker_entry.basename, .{
            .follow_symlinks = false,
        }) catch continue;

        if (stat.kind != .file) continue;

        var prefix_buffer: [classify_prefix_bytes]u8 = undefined;
        const prefix = walker_entry.dir.readFile(io, walker_entry.basename, &prefix_buffer) catch continue;
        const kind = classify(prefix) orelse continue;

        const rel_path = allocator.dupe(u8, walker_entry.path) catch return error.OutOfMemory;

        var entry: CatalogEntry = .{
            .rel_path = rel_path,
            .kind = kind,
            .size = stat.size,
            .mtime = stat.mtime,
        };

        extractMetadata(io, allocator, walker_entry.dir, walker_entry.basename, kind, &entry, &warnings, rel_path) catch |err| switch (err) {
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

    const owned = scan_ownership.takeTwoSlices(allocator, &entries, &warnings, freeEntries) catch return error.OutOfMemory;
    return .{
        .entries = owned.first,
        .warnings = owned.second,
    };
}

fn appendWarning(
    allocator: std.mem.Allocator,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
    reason: []const u8,
) !void {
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
    kind: ArtifactKind,
    entry: *CatalogEntry,
    warnings: *std.ArrayList(ScanWarning),
    rel_path: []const u8,
) !void {
    const file_bytes = dir.readFileAlloc(io, basename, allocator, .limited(metadata_max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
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

    const script_close = std.mem.indexOfPos(u8, file_bytes, json_start, "</script>") orelse {
        try appendWarning(allocator, warnings, rel_path, "missing closing script tag");
        return;
    };
    const json_raw = std.mem.trim(u8, file_bytes[json_start..script_close], " \t\r\n");

    if (json_raw.len == 0) {
        try appendWarning(allocator, warnings, rel_path, "empty embedded metadata");
        return;
    }

    const json_decoded = decodeScriptSafeJson(allocator, json_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer allocator.free(json_decoded);

    parseMetadata(allocator, json_decoded, kind, entry, warnings, rel_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
}

fn decodeScriptSafeJson(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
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
    var scanner = std.json.Scanner.initCompleteInput(allocator, json);
    defer scanner.deinit();

    const first = scanner.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
            return;
        },
    };
    if (first != .object_begin) {
        try appendWarning(allocator, warnings, rel_path, "embedded metadata is not a json object");
        return;
    }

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
                try handleMetadataKey(allocator, key_slice, kind, entry, &scanner, warnings, rel_path);
            },
            .allocated_string => |key_owned| {
                defer allocator.free(key_owned);
                try handleMetadataKey(allocator, key_owned, kind, entry, &scanner, warnings, rel_path);
            },
            else => {
                scanner.skipValue() catch {
                    try appendWarning(allocator, warnings, rel_path, "malformed json metadata");
                    return;
                };
            },
        }
    }

    if (entry.metadata.title == null or entry.metadata.title.?.len == 0) {
        const basename = std.fs.path.basename(rel_path);
        const stem = basename[0 .. basename.len - std.fs.path.extension(basename).len];
        entry.metadata.title = allocator.dupe(u8, stem) catch return error.OutOfMemory;
    }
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
    while (i.* < input.len and std.ascii.isWhitespace(input[i.*])) i.* += 1;
}

fn parseScriptTag(input: []const u8, script_start: usize) ?ScriptTag {
    if (script_start + 7 > input.len) return null;
    if (!std.ascii.eqlIgnoreCase(input[script_start .. script_start + 7], "<script")) return null;

    if (script_start + 7 < input.len and
        !std.ascii.isWhitespace(input[script_start + 7]) and
        input[script_start + 7] != '>' and
        input[script_start + 7] != '/')
    {
        return null;
    }

    var tag_end = script_start + 7;
    var in_single = false;
    var in_double = false;
    while (tag_end < input.len) : (tag_end += 1) {
        const ch = input[tag_end];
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

    var i = script_start + 7;
    var id_kind: ?ArtifactKind = null;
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
            if (i >= tag_end) break;

            if (input[i] == '\'' or input[i] == '"') {
                const quote = input[i];
                i += 1;
                const value_start = i;
                while (i < tag_end and input[i] != quote) i += 1;
                value = input[value_start..i];
                if (i < tag_end) i += 1;
            } else {
                const value_start = i;
                while (i < tag_end and !std.ascii.isWhitespace(input[i])) i += 1;
                value = input[value_start..i];
            }
        }

        if (std.ascii.eqlIgnoreCase(name, "id")) {
            if (value) |id_value| {
                if (std.ascii.eqlIgnoreCase(id_value, "plan-data")) id_kind = .plan;
                if (std.ascii.eqlIgnoreCase(id_value, "map-data")) id_kind = .map;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "type")) {
            type_seen = true;
            if (value) |type_value| {
                type_is_json = std.ascii.eqlIgnoreCase(type_value, "application/json");
            }
        }
    }

    if (id_kind == null) return null;
    if (type_seen and !type_is_json) return null;
    var content_start = tag_end + 1;
    while (content_start < input.len and std.ascii.isWhitespace(input[content_start])) content_start += 1;
    if (content_start >= input.len) return null;
    if (input[content_start] != '{' and input[content_start] != '[') return null;

    return ScriptTag{ .kind = id_kind.?, .tag_close = tag_end };
}

fn findArtifactScriptTag(input: []const u8, target_kind: ?ArtifactKind) ?ScriptTag {
    var cursor: usize = 0;
    while (cursor < input.len) {
        const rel = std.mem.indexOf(u8, input[cursor..], "<") orelse return null;
        const script_start = cursor + rel;
        const tag = parseScriptTag(input, script_start) orelse {
            cursor = script_start + 1;
            continue;
        };
        if (target_kind == null or tag.kind == target_kind.?) return tag;
        cursor = tag.tag_close + 1;
    }
    return null;
}

pub fn classify(prefix: []const u8) ?ArtifactKind {
    return (findArtifactScriptTag(prefix, null) orelse return null).kind;
}

fn isHidden(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []CatalogEntry) void {
    for (entries) |entry| {
        freeEntryMetadata(allocator, entry);
        allocator.free(entry.rel_path);
    }
    allocator.free(entries);
}

pub fn freeScanResult(allocator: std.mem.Allocator, result: ScanResult) void {
    freeEntries(allocator, result.entries);
    for (result.warnings) |warning| {
        allocator.free(warning.rel_path);
        allocator.free(warning.reason);
    }
    allocator.free(result.warnings);
}

fn freeEntryMetadata(allocator: std.mem.Allocator, entry: CatalogEntry) void {
    if (entry.metadata.title) |s| allocator.free(s);
    if (entry.metadata.project) |s| allocator.free(s);
    if (entry.metadata.status) |s| allocator.free(s);
    if (entry.metadata.generated_at) |s| allocator.free(s);
    if (entry.metadata.diagram_kind) |s| allocator.free(s);
}

pub const Catalog = struct {
    entries: []CatalogEntry,
    warnings: []ScanWarning,

    pub fn deinit(self: *Catalog, allocator: std.mem.Allocator) void {
        freeEntries(allocator, self.entries);
        for (self.warnings) |warning| {
            allocator.free(warning.rel_path);
            allocator.free(warning.reason);
        }
        allocator.free(self.warnings);
        allocator.destroy(self);
    }

    pub fn findEntry(self: *const Catalog, rel_path: []const u8) ?CatalogEntry {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.rel_path, rel_path)) return entry;
        }
        return null;
    }
};

fn entryLessThan(_: void, a: CatalogEntry, b: CatalogEntry) bool {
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
    return catalog;
}

pub fn writeCatalogJson(
    writer: *std.Io.Writer,
    catalog: *const Catalog,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"projects\":[");

    var first_project = true;
    var i: usize = 0;
    while (i < catalog.entries.len) {
        const group_name = catalog.entries[i].group();
        if (!first_project) try writer.writeAll(",");
        first_project = false;
        try writer.writeAll("{\"name\":");
        try appendJsonStringJson(writer, group_name);
        try writer.writeAll(",\"artifacts\":[");

        var first_artifact = true;
        while (i < catalog.entries.len and
            std.mem.eql(u8, catalog.entries[i].group(), group_name))
        {
            if (!first_artifact) try writer.writeAll(",");
            first_artifact = false;
            const entry = catalog.entries[i];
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
            });
            try writer.writeAll(",\"group\":");
            try appendJsonStringJson(writer, group_name);
            try writer.writeAll(",\"size\":");
            try writer.printInt(entry.size, 10, .lower, .{});
            try writer.writeAll(",\"mtime\":");
            try writer.printInt(entry.mtime.nanoseconds, 10, .lower, .{});
            if (entry.metadata.title) |s| {
                try writer.writeAll(",\"title\":");
                try appendJsonStringJson(writer, s);
            }
            if (entry.metadata.project) |s| {
                try writer.writeAll(",\"project\":");
                try appendJsonStringJson(writer, s);
            }
            if (entry.metadata.status) |s| {
                try writer.writeAll(",\"status\":");
                try appendJsonStringJson(writer, s);
            }
            if (entry.metadata.generated_at) |s| {
                try writer.writeAll(",\"generatedAt\":");
                try appendJsonStringJson(writer, s);
            }
            if (entry.metadata.diagram_kind) |s| {
                try writer.writeAll(",\"diagramKind\":");
                try appendJsonStringJson(writer, s);
            }
            try writer.writeAll("}");
            i += 1;
        }
        try writer.writeAll("]}");
    }
    if (first_project) {
        try writer.writeAll("{\"name\":\"Ungrouped\",\"artifacts\":[]}");
    }

    try writer.writeAll("],\"warnings\":[");
    for (catalog.warnings, 0..) |warning, w| {
        if (w > 0) try writer.writeAll(",");
        try writer.writeAll("{\"relPath\":");
        try appendJsonStringJson(writer, warning.rel_path);
        try writer.writeAll(",\"reason\":");
        try appendJsonStringJson(writer, warning.reason);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
}

fn appendJsonStringJson(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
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
            var buf: [6]u8 = undefined;
            const hex = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{byte}) catch unreachable;
            try writer.writeAll(hex);
        },
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

pub fn catalogJsonAlloc(
    allocator: std.mem.Allocator,
    catalog: *const Catalog,
) error{OutOfMemory}![]u8 {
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

pub const ScanFn = *const fn (io: std.Io, allocator: std.mem.Allocator, root: []const u8) ScanError!ScanResult;

pub const Scanner = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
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
        allocator: std.mem.Allocator,
        root: []const u8,
        interval_seconds: u32,
        scan_fn: ScanFn,
    ) Scanner {
        return .{
            .io = io,
            .allocator = allocator,
            .root = root,
            .interval_seconds = interval_seconds,
            .scan_fn = scan_fn,
        };
    }

    pub fn enableDiagnostics(self: *Scanner, stderr: *std.Io.Writer) void {
        self.stderr = stderr;
    }

    pub fn initialScan(self: *Scanner) void {
        self.runScan();
    }

    pub fn start(self: *Scanner) !void {
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
    }

    pub fn stop(self: *Scanner) void {
        self.shutdown.store(true, .release);
        self.wake_event.set(self.io);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        if (self.current) |catalog| {
            catalog.deinit(self.allocator);
            self.current = null;
        }
        self.freePrevWarnings();
    }

    fn freePrevWarnings(self: *Scanner) void {
        if (self.prev_warnings.len > 0) scan_ownership.freeWarnings(self.allocator, self.prev_warnings);
        self.prev_warnings = &.{};
    }

    pub fn runScan(self: *Scanner) void {
        const result = self.scan_fn(self.io, self.allocator, self.root) catch |err| {
            self.mutex.lockUncancelable(self.io);
            self.last_scan_failed = true;
            self.mutex.unlock(self.io);
            self.reportScanFailure(err);
            return;
        };
        const new_catalog = buildCatalog(self.allocator, result) catch |err| {
            self.mutex.lockUncancelable(self.io);
            self.last_scan_failed = true;
            self.mutex.unlock(self.io);
            self.reportScanFailure(err);
            return;
        };

        self.mutex.lockUncancelable(self.io);
        const old = self.current;
        self.current = new_catalog;
        self.last_scan_failed = false;
        self.mutex.unlock(self.io);

        if (old) |c| c.deinit(self.allocator);

        self.reportScanSuccess(new_catalog);
    }

    fn reportScanFailure(self: *Scanner, err: anyerror) void {
        if (self.prev_scan_failed) return;
        self.prev_scan_failed = true;
        self.freePrevWarnings();
        if (self.stderr) |w| {
            w.print("matcha serve: scan failed: {s}\n", .{@errorName(err)}) catch {};
        }
    }

    fn reportScanSuccess(self: *Scanner, catalog: *const Catalog) void {
        if (self.prev_scan_failed) {
            if (self.stderr) |w| {
                w.writeAll("matcha serve: scan recovered\n") catch {};
            }
        }
        self.prev_scan_failed = false;

        if (self.stderr) |w| {
            for (catalog.warnings) |warning| {
                if (!warningPresent(self.prev_warnings, warning)) {
                    w.print("matcha serve: warning: {s}: {s}\n", .{ warning.rel_path, warning.reason }) catch {};
                }
            }
        }

        self.freePrevWarnings();
        if (catalog.warnings.len == 0) {
            self.prev_warnings = &.{};
            return;
        }
        self.prev_warnings = scan_ownership.duplicateWarnings(self.allocator, catalog.warnings) catch &.{};
    }

    pub fn snapshotLock(self: *Scanner) SnapshotGuard {
        self.mutex.lockUncancelable(self.io);
        return .{ .scanner = self, .catalog = self.current };
    }

    fn worker(self: *Scanner) void {
        while (true) {
            if (self.shutdown.load(.acquire)) return;
            const duration = std.Io.Clock.Duration{
                .raw = std.Io.Duration.fromSeconds(@intCast(self.interval_seconds)),
                .clock = .awake,
            };
            self.wake_event.waitTimeout(self.io, .{ .duration = duration }) catch {};
            self.wake_event.reset();
            if (self.shutdown.load(.acquire)) return;
            self.runScan();
        }
    }
};

fn warningPresent(prev: []const ScanWarning, warning: ScanWarning) bool {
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
        return self.catalog;
    }

    pub fn release(self: *SnapshotGuard) void {
        self.scanner.mutex.unlock(self.scanner.io);
    }
};

test "classify detects plan marker" {
    try std.testing.expectEqual(ArtifactKind.plan, classify(
        \\<html><script type="application/json" id="plan-data">{"title":"x"}</script></html>
    ).?);
}

test "classify detects map marker" {
    try std.testing.expectEqual(ArtifactKind.map, classify(
        \\<html><script type="application/json" id="map-data">{"title":"x"}</script></html>
    ).?);
}

test "classify detects plan marker when id attribute comes first" {
    try std.testing.expectEqual(ArtifactKind.plan, classify(
        \\<html><script id="plan-data" type='application/json'>{"title":"x"}</script></html>
    ).?);
}

test "classify detects map marker in single-quoted script attributes" {
    try std.testing.expectEqual(ArtifactKind.map, classify(
        \\<html><script id='map-data' type='application/json'>{"title":"x"}</script></html>
    ).?);
}

test "classify accepts legacy id-only marker" {
    try std.testing.expectEqual(ArtifactKind.plan, classify(
        \\<html><script id="plan-data">{"title":"x"}</script></html>
    ).?);
}

test "classify prefers the first marker when both appear" {
    const html =
        \\<html><script type="application/json" id="plan-data"></script><script type="application/json" id="map-data"></script></html>
    ;
    try std.testing.expectEqual(ArtifactKind.plan, classify(html).?);
}

test "classify rejects unrelated html" {
    try std.testing.expect(classify("<html><body>nothing here</body></html>") == null);
}

test "classify rejects empty input" {
    try std.testing.expect(classify("") == null);
}

test "classify rejects false marker-like text outside the script element" {
    try std.testing.expect(classify("<p>id=\"plan-data\" but not in a script</p>") == null);
}

test "scan classifies nested plan and map html regardless of filename" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("project-a/sub");
    try tmp.dir.makePath("project-b");

    const plan_html =
        \\<!DOCTYPE html><html><head></head><body>
        \\  <script type="application/json" id="plan-data">{"title":"Plan A"}</script>
        \\</body></html>
    ;
    const map_html =
        \\<!DOCTYPE html><html><head></head><body>
        \\  <script type="application/json" id="map-data">{"title":"Map B"}</script>
        \\</body></html>
    ;

    try tmp.dir.writeFile("project-a/sub/anything.html", plan_html);
    try tmp.dir.writeFile("project-b/other.html", map_html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    var saw_plan = false;
    var saw_map = false;
    for (entries) |entry| {
        if (std.mem.endsWith(u8, entry.rel_path, "anything.html")) {
            try std.testing.expectEqual(ArtifactKind.plan, entry.kind);
            saw_plan = true;
        } else if (std.mem.endsWith(u8, entry.rel_path, "other.html")) {
            try std.testing.expectEqual(ArtifactKind.map, entry.kind);
            saw_map = true;
        } else {
            try std.testing.expect(false);
        }
    }
    try std.testing.expect(saw_plan);
    try std.testing.expect(saw_map);
}

test "scan omits unrelated html and non-html files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile("unrelated.html", "<html><body>no marker</body></html>");
    try tmp.dir.writeFile("notes.txt", "id=\"plan-data\" in a text file");
    try tmp.dir.writeFile("plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("plan.html", entries[0].rel_path);
    try std.testing.expectEqual(ArtifactKind.plan, entries[0].kind);
}

test "scan rejects marker-like text outside the embedded script element" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile("decoy.html",
        \\<html><body><p>id="plan-data"</p></body></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "scan applies case-insensitive html extension" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile("UPPER.HTML",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("UPPER.HTML", entries[0].rel_path);
}

test "scan normalizes relative paths with forward slashes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("nested/deep");
    try tmp.dir.writeFile("nested/deep/plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("nested/deep/plan.html", entries[0].rel_path);
    try std.testing.expect(std.mem.indexOfScalar(u8, entries[0].rel_path, '\\') == null);
}

test "scan entries contain metadata only and no html body" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const body_payload = "UNIQUE_BODY_MARKER_SHOULD_NOT_LEAK";
    const html = "<html><script type=\"application/json\" id=\"plan-data\">{}</script><body>" ++
        body_payload ++ "</body></html>";
    try tmp.dir.writeFile("plan.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expect(entries[0].size > 0);
    for (entries) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.rel_path, body_payload) == null);
    }
}

test "scan skips hidden administrative directories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath(".git");
    try tmp.dir.makePath("visible");
    try tmp.dir.writeFile(".git/hidden.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );
    try tmp.dir.writeFile("visible/plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("visible/plan.html", entries[0].rel_path);
}

test "scan skips symlinks that point outside the root" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile("outside.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const target = try std.fmt.allocPrint(allocator, "{s}/outside.html", .{outside.dir.path.?});
    defer allocator.free(target);

    tmp.dir.symLink(target, "link.html", .{}) catch return;
    tmp.dir.symLink(outside.dir.path.?, "linkdir", .{}) catch return;

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    for (entries) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.rel_path, "link.html"));
        try std.testing.expect(!std.mem.startsWith(u8, entry.rel_path, "linkdir"));
    }
}

test "scan does not retain artifact bodies in the catalog" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const leak_marker = "LEAK_CHECK_TOKEN";
    try tmp.dir.writeFile("plan.html", "<html><script type=\"application/json\" id=\"plan-data\">{}</script>" ++
        leak_marker ++ "</html>");
    try tmp.dir.writeFile("map.html", "<html><script type=\"application/json\" id=\"map-data\">{}</script>" ++
        leak_marker ++ "</html>");

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    for (entries) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.rel_path, leak_marker) == null);
        try std.testing.expect(entry.rel_path.len > 0);
    }
}

fn writePlanFixture(dir: std.Io.Dir, name: []const u8, json_payload: []const u8) !void {
    const html = "<html><head><title>x</title></head><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">\n" ++
        json_payload ++
        "\n  </script></body></html>";
    try dir.writeFile(name, html);
}

fn writeMapFixture(dir: std.Io.Dir, name: []const u8, json_payload: []const u8) !void {
    const html = "<html><head><title>x</title></head><body>" ++
        "<script type=\"application/json\" id=\"map-data\">\n" ++
        json_payload ++
        "\n  </script></body></html>";
    try dir.writeFile(name, html);
}

test "scan extracts complete plan metadata" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload =
        \\{"title":"Plan Title","project":"alpha","status":"planned","generatedAt":"2026-07-24T10:00:00Z"}
    ;
    try writePlanFixture(tmp.dir, "plan.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Plan Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("alpha", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("planned", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T10:00:00Z", entries[0].metadata.generated_at.?);
    try std.testing.expect(entries[0].metadata.diagram_kind == null);
}

test "scan extracts complete map metadata including diagram kind" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload =
        \\{"title":"Map Title","project":"beta","status":"draft","generatedAt":"2026-07-24T11:00:00Z","diagramKind":"class","elements":[]}
    ;
    try writeMapFixture(tmp.dir, "map.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(ArtifactKind.map, entries[0].kind);
    try std.testing.expectEqualStrings("Map Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("beta", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("draft", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T11:00:00Z", entries[0].metadata.generated_at.?);
    try std.testing.expectEqualStrings("class", entries[0].metadata.diagram_kind.?);
}

test "scan does not read diagramKind from plan artifacts" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload =
        \\{"title":"Plan","diagramKind":"class"}
    ;
    try writePlanFixture(tmp.dir, "plan.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Plan", entries[0].metadata.title.?);
    try std.testing.expect(entries[0].metadata.diagram_kind == null);
}

test "scan applies filename title fallback when title is missing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{}";
    try writePlanFixture(tmp.dir, "my-plan.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("my-plan", entries[0].metadata.title.?);
    try std.testing.expect(entries[0].metadata.project == null);
    try std.testing.expect(entries[0].metadata.status == null);
}

test "scan applies filename title fallback when title is empty string" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{\"title\":\"\"}";
    try writePlanFixture(tmp.dir, "empty-title.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("empty-title", entries[0].metadata.title.?);
}

test "group follows embedded project before directory before ungrouped" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("nested/dir");

    try writePlanFixture(tmp.dir, "nested/dir/a.html",
        \\{"title":"A","project":"embedded-project"}
    );
    try writePlanFixture(tmp.dir, "nested/dir/b.html",
        \\{"title":"B"}
    );
    try writePlanFixture(tmp.dir, "c.html",
        \\{"title":"C"}
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 3), entries.len);
    for (entries) |entry| {
        if (std.mem.endsWith(u8, entry.rel_path, "a.html")) {
            try std.testing.expectEqualStrings("embedded-project", entry.group());
        } else if (std.mem.endsWith(u8, entry.rel_path, "b.html")) {
            try std.testing.expectEqualStrings("nested", entry.group());
        } else if (std.mem.eql(u8, entry.rel_path, "c.html")) {
            try std.testing.expectEqualStrings("Ungrouped", entry.group());
        }
    }
}

test "group ignores empty embedded project and falls back to directory" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("real-dir");
    try writePlanFixture(tmp.dir, "real-dir/a.html",
        \\{"title":"A","project":""}
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("real-dir", entries[0].group());
}

test "scan records a warning for malformed json metadata and keeps the entry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{not valid json";
    try writePlanFixture(tmp.dir, "bad.html", payload);
    try writePlanFixture(tmp.dir, "good.html",
        \\{"title":"Good"}
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
    var saw_bad_warning = false;
    for (result.warnings) |warning| {
        if (std.mem.endsWith(u8, warning.rel_path, "bad.html")) {
            try std.testing.expect(warning.reason.len > 0);
            saw_bad_warning = true;
        }
    }
    try std.testing.expect(saw_bad_warning);
}

test "scan records a warning for missing closing script tag" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const html = "<html><script type=\"application/json\" id=\"plan-data\">{\"title\":\"X\"";
    try tmp.dir.writeFile("unclosed.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
}

test "scan decodes script-safe escaped less-than characters" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{\"title\":\"has \\u003cscript\\u003e tag\",\"project\":\"p\"}";
    try writePlanFixture(tmp.dir, "escaped.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("has <script> tag", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("p", entries[0].metadata.project.?);
}

test "scan ignores deceptive duplicate markers outside the metadata block" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{\"title\":\"Real Title\"}";
    const html = "<html><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">\n" ++ payload ++ "\n</script>" ++
        "<p>type=\"application/json\" id=\"plan-data\"</p></body></html>";
    try tmp.dir.writeFile("dup.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Real Title", entries[0].metadata.title.?);
}

test "scan rejects oversized embedded metadata with a warning" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var huge_payload: std.ArrayList(u8) = .empty;
    defer huge_payload.deinit(allocator);
    try huge_payload.appendSlice(allocator, "{\"title\":\"Big\",\"junk\":\"");
    while (huge_payload.items.len < metadata_max_bytes + 1024) {
        try huge_payload.appendSlice(allocator, "x");
    }
    try huge_payload.appendSlice(allocator, "\"}");

    const html = "<html><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">\n" ++
        huge_payload.items ++ "\n</script></body></html>";
    try tmp.dir.writeFile("huge.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
}

test "scan extracts metadata against renderer-produced plan fixture" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, "{s}/rendered-plan.html", .{tmp.dir.path.?});
    defer allocator.free(output_path);

    const render_html = @import("../render/render_html.zig");
    try render_html.writePlanHtml(
        std.testing.io,
        output_path,
        "Rendered Plan Title",
        "{\"title\":\"Rendered Plan Title\",\"project\":\"matcha\",\"status\":\"planned\",\"generatedAt\":\"2026-07-24T00:00:00Z\"}",
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(ArtifactKind.plan, entries[0].kind);
    try std.testing.expectEqualStrings("Rendered Plan Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("matcha", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("planned", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T00:00:00Z", entries[0].metadata.generated_at.?);
}

test "scan extracts metadata against renderer-produced map fixture" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, "{s}/rendered-map.html", .{tmp.dir.path.?});
    defer allocator.free(output_path);

    const render_html = @import("../render/render_html.zig");
    try render_html.writeMapHtml(
        std.testing.io,
        output_path,
        "Rendered Map Title",
        "{\"title\":\"Rendered Map Title\",\"project\":\"matcha\",\"status\":\"draft\",\"generatedAt\":\"2026-07-24T01:00:00Z\",\"diagramKind\":\"class\",\"elements\":[]}",
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(ArtifactKind.map, entries[0].kind);
    try std.testing.expectEqualStrings("Rendered Map Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("matcha", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("draft", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T01:00:00Z", entries[0].metadata.generated_at.?);
    try std.testing.expectEqualStrings("class", entries[0].metadata.diagram_kind.?);
}

test "scan skips nested arrays and objects while reading top-level keys" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator,
        \\{"title":"Top","project":"p","status":"ready","generatedAt":"2026-01-01T00:00:00Z","bigNested":
    );
    try payload.appendSlice(allocator, "{\"a\":[");
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        if (i > 0) try payload.appendSlice(allocator, ",");
        try payload.appendSlice(allocator, "{\"k\":[1,2,3]}");
    }
    try payload.appendSlice(allocator, "]} }");

    try writePlanFixture(tmp.dir, "nested.html", payload.items);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Top", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("p", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("ready", entries[0].metadata.status.?);
}

test "decodeScriptSafeJson reverses matcha escapes" {
    const allocator = std.testing.allocator;
    const input = "before\\u003cmid\\u003eafter\\u003C/script\\u003E";
    const decoded = try decodeScriptSafeJson(allocator, input);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("before<mid>after</script>", decoded);
}

test "decodeScriptSafeJson passes through non-escaped content" {
    const allocator = std.testing.allocator;
    const input = "plain text with unicode \u{1f600} and backslash-n \\n";
    const decoded = try decodeScriptSafeJson(allocator, input);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(input, decoded);
}

const FakeScanSource = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    next: usize = 0,
    results: std.ArrayList(ScanResult) = .empty,
    in_progress: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    scan_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    block_until_release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.Io.Condition = .init,

    fn deinit(self: *FakeScanSource) void {
        for (self.results.items) |r| freeScanResult(self.allocator, r);
        self.results.deinit(self.allocator);
    }

    fn scanFn(io: std.Io, allocator: std.mem.Allocator, root: []const u8) ScanError!ScanResult {
        _ = root;
        const self = fake_scan_state orelse return error.Unexpected;
        _ = io;
        _ = allocator;

        const prev = self.in_progress.swap(true, .acq_rel);
        if (prev) {
            std.debug.panic("overlapping scan detected", .{});
        }
        _ = self.scan_count.fetchAdd(1, .monotonic);

        if (self.block_until_release.load(.acquire)) {
            self.released.waitUncancelable(self.io, &overlap_mutex);
        }

        self.in_progress.store(false, .release);

        const idx = self.next;
        self.next += 1;
        if (idx >= self.results.items.len) return error.Unexpected;
        const canned = self.results.items[idx];
        return dupeScanResult(self.allocator, canned) catch return error.OutOfMemory;
    }
};

var fake_scan_state: ?*FakeScanSource = null;
var overlap_mutex: std.Io.Mutex = .init;

fn dupeScanResult(allocator: std.mem.Allocator, result: ScanResult) !ScanResult {
    var entries: std.ArrayList(CatalogEntry) = .empty;
    errdefer {
        for (entries.items) |e| {
            freeEntryMetadata(allocator, e);
            allocator.free(e.rel_path);
        }
        entries.deinit(allocator);
    }
    for (result.entries) |entry| {
        const rel = try allocator.dupe(u8, entry.rel_path);
        errdefer allocator.free(rel);
        var md: ArtifactMetadata = .{};
        errdefer freeEntryMetadata(allocator, .{ .rel_path = "", .kind = entry.kind, .size = entry.size, .mtime = entry.mtime, .metadata = md });
        if (entry.metadata.title) |s| md.title = try allocator.dupe(u8, s);
        if (entry.metadata.project) |s| md.project = try allocator.dupe(u8, s);
        if (entry.metadata.status) |s| md.status = try allocator.dupe(u8, s);
        if (entry.metadata.generated_at) |s| md.generated_at = try allocator.dupe(u8, s);
        if (entry.metadata.diagram_kind) |s| md.diagram_kind = try allocator.dupe(u8, s);
        try entries.append(allocator, .{
            .rel_path = rel,
            .kind = entry.kind,
            .size = entry.size,
            .mtime = entry.mtime,
            .metadata = md,
        });
    }

    var warnings: std.ArrayList(ScanWarning) = .empty;
    errdefer {
        for (warnings.items) |w| {
            allocator.free(w.rel_path);
            allocator.free(w.reason);
        }
        warnings.deinit(allocator);
    }
    for (result.warnings) |w| {
        const rel = try allocator.dupe(u8, w.rel_path);
        errdefer allocator.free(rel);
        const reason = try allocator.dupe(u8, w.reason);
        errdefer allocator.free(reason);
        try warnings.append(allocator, .{ .rel_path = rel, .reason = reason });
    }

    const owned = try scan_ownership.takeTwoSlices(allocator, &entries, &warnings, freeEntries);
    return .{ .entries = owned.first, .warnings = owned.second };
}

fn cannedResult(allocator: std.mem.Allocator, entries: []const CatalogEntry) !ScanResult {
    var owned: std.ArrayList(CatalogEntry) = .empty;
    errdefer {
        for (owned.items) |e| {
            freeEntryMetadata(allocator, e);
            allocator.free(e.rel_path);
        }
        owned.deinit(allocator);
    }
    for (entries) |entry| {
        const rel = try allocator.dupe(u8, entry.rel_path);
        errdefer allocator.free(rel);
        var md: ArtifactMetadata = .{};
        errdefer freeEntryMetadata(allocator, .{ .rel_path = "", .kind = entry.kind, .size = entry.size, .mtime = entry.mtime, .metadata = md });
        if (entry.metadata.title) |s| md.title = try allocator.dupe(u8, s);
        if (entry.metadata.project) |s| md.project = try allocator.dupe(u8, s);
        if (entry.metadata.status) |s| md.status = try allocator.dupe(u8, s);
        if (entry.metadata.generated_at) |s| md.generated_at = try allocator.dupe(u8, s);
        if (entry.metadata.diagram_kind) |s| md.diagram_kind = try allocator.dupe(u8, s);
        try owned.append(allocator, .{
            .rel_path = rel,
            .kind = entry.kind,
            .size = entry.size,
            .mtime = entry.mtime,
            .metadata = md,
        });
    }
    return .{ .entries = try owned.toOwnedSlice(allocator), .warnings = &.{} };
}

fn freeCannedResult(allocator: std.mem.Allocator, result: ScanResult) void {
    freeScanResult(allocator, result);
}

fn cannedResultWithWarnings(
    allocator: std.mem.Allocator,
    entries: []const CatalogEntry,
    warnings: []const ScanWarning,
) !ScanResult {
    var result = try cannedResult(allocator, entries);
    errdefer freeScanResult(allocator, result);
    var owned: std.ArrayList(ScanWarning) = .empty;
    errdefer {
        for (owned.items) |w| {
            allocator.free(w.rel_path);
            allocator.free(w.reason);
        }
        owned.deinit(allocator);
    }
    for (warnings) |w| {
        const rel = try allocator.dupe(u8, w.rel_path);
        errdefer allocator.free(rel);
        const reason = try allocator.dupe(u8, w.reason);
        errdefer allocator.free(reason);
        try owned.append(allocator, .{ .rel_path = rel, .reason = reason });
    }
    result.warnings = try owned.toOwnedSlice(allocator);
    return result;
}

test "buildCatalog sorts entries by group, kind, then rel_path" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "z/top.html", .kind = .plan, .size = 1, .mtime = .zero },
        .{ .rel_path = "a/sub/plan.html", .kind = .plan, .size = 1, .mtime = .zero, .metadata = .{ .project = "alpha" } },
        .{ .rel_path = "a/sub/map.html", .kind = .map, .size = 1, .mtime = .zero, .metadata = .{ .project = "alpha" } },
        .{ .rel_path = "a/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    try std.testing.expectEqualStrings("alpha", catalog.entries[0].group());
    try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[0].kind);
    try std.testing.expectEqualStrings("a/sub/plan.html", catalog.entries[0].rel_path);

    try std.testing.expectEqualStrings("alpha", catalog.entries[1].group());
    try std.testing.expectEqual(ArtifactKind.map, catalog.entries[1].kind);
    try std.testing.expectEqualStrings("a/sub/map.html", catalog.entries[1].rel_path);

    try std.testing.expectEqualStrings("a", catalog.entries[2].group());
    try std.testing.expectEqualStrings("a/plan.html", catalog.entries[2].rel_path);

    try std.testing.expectEqualStrings("Ungrouped", catalog.entries[3].group());
    try std.testing.expectEqualStrings("z/top.html", catalog.entries[3].rel_path);
}

test "writeCatalogJson produces sorted JSON with no absolute paths" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "proj/plan.html", .kind = .plan, .size = 4096, .mtime = .{ .nanoseconds = 1753000000000000000 }, .metadata = .{ .title = "Plan One", .project = "proj", .status = "planned", .generated_at = "2026-07-24T00:00:00Z" } },
        .{ .rel_path = "proj/map.html", .kind = .map, .size = 8192, .mtime = .{ .nanoseconds = 1753000000000000001 }, .metadata = .{ .title = "Map One", .project = "proj", .diagram_kind = "class" } },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "/tmp/") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "/Users/") == null);

    const plan_pos = std.mem.indexOf(u8, json, "plan.html").?;
    const map_pos = std.mem.indexOf(u8, json, "map.html").?;
    try std.testing.expect(plan_pos < map_pos);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"projects\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"proj\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"map\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"diagramKind\":\"class\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"generatedAt\":\"2026-07-24T00:00:00Z\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"warnings\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"url\":\"/artifacts/proj/plan.html\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"url\":\"/artifacts/proj/map.html\"") != null);
}

test "writeCatalogJson emits a valid empty projects shape" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{});
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"Ungrouped\",\"artifacts\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"warnings\":[]") != null);
}

test "writeCatalogJson omits absent optional metadata" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "x/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"title\":\"plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"project\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"status\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"generatedAt\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"diagramKind\"") == null);
}

test "Catalog.findEntry locates recognized artifacts and rejects others" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "proj/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
        .{ .rel_path = "proj/map.html", .kind = .map, .size = 1, .mtime = .zero },
        .{ .rel_path = "other/x.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    try std.testing.expect(catalog.findEntry("proj/plan.html") != null);
    try std.testing.expect(catalog.findEntry("proj/map.html") != null);
    try std.testing.expect(catalog.findEntry("other/x.html") != null);
    try std.testing.expect(catalog.findEntry("plain.html") == null);
    try std.testing.expect(catalog.findEntry("proj/missing.html") == null);
    try std.testing.expect(catalog.findEntry("") == null);
    try std.testing.expect(catalog.findEntry("../escape.html") == null);
}

test "scanner publishes initial catalog before start" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "a/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    var guard = scanner.snapshotLock();
    defer guard.release();
    const catalog = guard.get() orelse return error.NoCatalog;
    try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
    try std.testing.expectEqualStrings("a/plan.html", catalog.entries[0].rel_path);
}

test "scanner reflects added, changed, and deleted artifacts across scans" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 10, .mtime = .zero, .metadata = .{ .title = "A" } },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 99, .mtime = .zero, .metadata = .{ .title = "A" } },
        .{ .rel_path = "p/b.html", .kind = .map, .size = 20, .mtime = .zero, .metadata = .{ .title = "B" } },
    });
    try source.results.append(allocator, r1);
    const r2 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/b.html", .kind = .map, .size = 20, .mtime = .zero, .metadata = .{ .title = "B" } },
    });
    try source.results.append(allocator, r2);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
        try std.testing.expectEqual(@as(u64, 10), catalog.entries[0].size);
    }

    scanner.runScan();
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 2), catalog.entries.len);
        try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[0].kind);
        try std.testing.expectEqual(@as(u64, 99), catalog.entries[0].size);
        try std.testing.expectEqual(ArtifactKind.map, catalog.entries[1].kind);
    }

    scanner.runScan();
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
        try std.testing.expectEqual(ArtifactKind.map, catalog.entries[0].kind);
    }
}

test "scanner keeps prior catalog when a scan fails" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    scanner.runScan();
    try std.testing.expect(scanner.last_scan_failed);

    var guard = scanner.snapshotLock();
    defer guard.release();
    const catalog = guard.get().?;
    try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
}

test "scanner does not overlap slow scans" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 2, .mtime = .zero },
    });
    try source.results.append(allocator, r1);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    source.block_until_release.store(true, .release);

    try scanner.start();

    var waited: usize = 0;
    while (source.scan_count.load(.monotonic) < 2 and waited < 1000) : (waited += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(source.in_progress.load(.acquire));

    source.released.broadcast(std.testing.io);
    scanner.stop();

    try std.testing.expect(source.scan_count.load(.monotonic) >= 2);
}

test "scanner stop joins the worker and releases the snapshot" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    try scanner.start();
    scanner.stop();

    try std.testing.expect(scanner.current == null);
    try std.testing.expect(scanner.thread == null);
}

const DiagCapture = struct {
    buffer: [4096]u8 = undefined,
    writer: std.Io.Writer = .{ .context = undefined },

    fn init() DiagCapture {
        var cap: DiagCapture = .{};
        cap.writer = .fixed(&cap.buffer);
        return cap;
    }

    fn written(self: *const DiagCapture) []const u8 {
        return self.buffer[0..self.writer.end];
    }
};

test "scanner reports new warnings on first successful scan" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const out = cap.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "matcha serve: warning: bad.html: malformed json metadata") != null);
}

test "scanner deduplicates unchanged warnings across scans" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r1);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_first = cap.writer.end;
    scanner.runScan();
    const after_second = cap.writer.end;

    const second_output = cap.buffer[after_first..after_second];
    try std.testing.expectEqual(@as(usize, 0), second_output.len);
}

test "scanner reports a warning that changes reason" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "missing closing script tag" },
    });
    try source.results.append(allocator, r1);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_first = cap.writer.end;
    scanner.runScan();
    const second_output = cap.buffer[after_first..cap.writer.end];
    try std.testing.expect(std.mem.indexOf(u8, second_output, "missing closing script tag") != null);
}

test "scanner reports a warning that reappears after disappearing" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{});
    try source.results.append(allocator, r1);
    const r2 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r2);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_first = cap.writer.end;
    scanner.runScan();
    const after_second = cap.writer.end;
    scanner.runScan();
    const after_third = cap.writer.end;

    try std.testing.expectEqual(@as(usize, 0), cap.buffer[after_first..after_second].len);
    const third = cap.buffer[after_second..after_third];
    try std.testing.expect(std.mem.indexOf(u8, third, "warning: bad.html: malformed json metadata") != null);
}

test "scanner reports scan failure once and recovery once" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    const r3 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 2, .mtime = .zero },
    });
    try source.results.append(allocator, r3);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_initial = cap.writer.end;
    scanner.runScan();
    const after_first_failure = cap.writer.end;
    scanner.runScan();
    const after_second_failure = cap.writer.end;
    scanner.runScan();
    const after_recovery = cap.writer.end;

    const failure_out = cap.buffer[after_initial..after_first_failure];
    try std.testing.expect(std.mem.indexOf(u8, failure_out, "matcha serve: scan failed") != null);
    try std.testing.expectEqual(@as(usize, 0), cap.buffer[after_first_failure..after_second_failure].len);
    const recovery_out = cap.buffer[after_second_failure..after_recovery];
    try std.testing.expect(std.mem.indexOf(u8, recovery_out, "matcha serve: scan recovered") != null);
}

test "scanner keeps prior catalog on scan failure and recovers automatically" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 42, .mtime = .zero },
    });
    try source.results.append(allocator, r1);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    scanner.runScan();
    try std.testing.expect(scanner.last_scan_failed);

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
    }

    scanner.runScan();
    try std.testing.expect(!scanner.last_scan_failed);
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(u64, 42), catalog.entries[0].size);
    }
}

test "scanner diagnostics never print embedded document contents" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const out = cap.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "/tmp/test") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "{\"title\"") == null);
}
