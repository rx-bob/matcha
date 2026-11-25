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

pub fn decodeScriptSafeJson(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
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
