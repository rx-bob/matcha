const std = @import("std");

pub const schema_version: u32 = 1;
pub const max_document_bytes: usize = 64 * 1024 * 1024;
pub const max_records: usize = 4_000_000;

pub const NavError = error{
    InvalidJson,
    InvalidNavIndex,
    DocumentTooLarge,
    OutOfMemory,
};

pub const Side = enum {
    head,
    base,
};

pub const SideState = enum {
    ready,
    sliced,
    unavailable,
};

pub const SideStatus = struct {
    state: SideState = .unavailable,
    truncated: bool = false,
    included_files: u32 = 0,
    total_files: u32 = 0,
    message: ?[]const u8 = null,
};

pub const Pos = struct {
    line: u32,
    col: u32,
};

pub const Range = struct {
    start_line: u32,
    start_col: u32,
    end_line: u32,
    end_col: u32,
};

pub const Occurrence = struct {
    range: Range,
    symbol_id: u32,
    is_definition: bool,
};

pub const Symbol = struct {
    name: []const u8,
    hover_md: []const u8,
    external: bool,
    def_file: ?u32 = null,
    def_range: ?Range = null,
};

pub const RefLocation = struct {
    file_id: u32,
    range: Range,
};

pub const FileIndex = struct {
    path: []const u8,
    blob_id: ?u32 = null,
    occurrences: []const Occurrence = &.{},
};

pub const FileInput = struct {
    path: []const u8,
    blob_id: ?u32 = null,
    occurrences: []const Occurrence = &.{},
};

pub const Location = struct {
    path: []const u8,
    start_line: u32,
    start_col: u32,
    end_line: u32,
    end_col: u32,
    external: bool = false,
};

pub const LocationsResult = struct {
    locations: []const Location = &.{},

    pub fn deinit(self: LocationsResult, allocator: std.mem.Allocator) void {
        for (self.locations) |loc| allocator.free(loc.path);
        if (self.locations.len > 0) allocator.free(self.locations);
    }
};

pub const HoverResult = struct {
    found: bool = false,
    symbol_name: []const u8 = "",
    markdown: []const u8 = "",
    external: bool = false,
    range: ?Range = null,

    pub fn deinit(self: HoverResult, allocator: std.mem.Allocator) void {
        if (self.symbol_name.len > 0) allocator.free(self.symbol_name);
        if (self.markdown.len > 0) allocator.free(self.markdown);
    }
};

const SnapshotWire = struct {
    schema_version: u32 = schema_version,
    files: []const FileIndex = &.{},
    symbols: []const Symbol = &.{},
    refs_offsets: []const u32 = &.{},
    refs: []const RefLocation = &.{},
    truncated: bool = false,
    included_files: u32 = 0,
    total_files: u32 = 0,
};

const DualBundleWire = struct {
    schema_version: u32 = schema_version,
    blobs: []const []const u8 = &.{},
    head: ?SnapshotWire = null,
    base: ?SnapshotWire = null,
    head_status: SideStatus = .{},
    base_status: SideStatus = .{},
};

pub const Snapshot = struct {
    schema_version: u32 = schema_version,
    files: []const FileIndex = &.{},
    symbols: []const Symbol = &.{},
    refs_offsets: []const u32 = &.{},
    refs: []const RefLocation = &.{},
    truncated: bool = false,
    included_files: u32 = 0,
    total_files: u32 = 0,
    max_ends: []const Pos = &.{},
    max_end_offsets: []const u32 = &.{},
    path_index: std.StringHashMapUnmanaged(u32) = .empty,
    arena: ?std.heap.ArenaAllocator = null,

    pub fn buildAlloc(
        allocator: std.mem.Allocator,
        files_input: []const FileInput,
        symbols_input: []const Symbol,
    ) NavError!Snapshot {
        if (files_input.len > max_records or symbols_input.len > max_records) {
            return error.InvalidNavIndex;
        }
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        const files = try aa.alloc(FileIndex, files_input.len);
        var path_index: std.StringHashMapUnmanaged(u32) = .empty;
        try path_index.ensureTotalCapacity(aa, @intCast(files_input.len));

        var total_occurrences: usize = 0;
        for (files_input, 0..) |input, i| {
            if (input.path.len == 0) return error.InvalidNavIndex;
            if (input.occurrences.len > max_records) return error.InvalidNavIndex;
            const owned_path = try aa.dupe(u8, input.path);
            const gop = path_index.getOrPutAssumeCapacity(owned_path);
            if (gop.found_existing) return error.InvalidNavIndex;
            gop.value_ptr.* = @intCast(i);

            const occs = try aa.alloc(Occurrence, input.occurrences.len);
            for (input.occurrences, 0..) |occ, j| {
                if (!validRange(occ.range) or occ.symbol_id >= symbols_input.len) {
                    return error.InvalidNavIndex;
                }
                occs[j] = occ;
            }
            std.mem.sort(Occurrence, occs, {}, lessThanOccurrence);
            files[i] = .{
                .path = owned_path,
                .blob_id = input.blob_id,
                .occurrences = occs,
            };
            total_occurrences += occs.len;
            if (total_occurrences > max_records) return error.InvalidNavIndex;
        }

        const symbols = try aa.alloc(Symbol, symbols_input.len);
        for (symbols_input, 0..) |sym, i| {
            if (sym.def_file) |df| {
                if (df >= files.len or sym.def_range == null) return error.InvalidNavIndex;
            }
            if (sym.def_range) |dr| {
                if (!validRange(dr) or sym.def_file == null) return error.InvalidNavIndex;
            }
            if (sym.external and sym.def_file != null) return error.InvalidNavIndex;
            symbols[i] = .{
                .name = try aa.dupe(u8, sym.name),
                .hover_md = try aa.dupe(u8, sym.hover_md),
                .external = sym.external,
                .def_file = sym.def_file,
                .def_range = sym.def_range,
            };
        }

        const refs_offsets = try aa.alloc(u32, symbols.len + 1);
        const counts = try aa.alloc(u32, symbols.len);
        @memset(counts, 0);
        for (files) |file| {
            for (file.occurrences) |occ| {
                counts[occ.symbol_id] += 1;
            }
        }
        var offset: u32 = 0;
        for (counts, 0..) |count, i| {
            refs_offsets[i] = offset;
            offset += count;
        }
        refs_offsets[symbols.len] = offset;
        std.debug.assert(offset == total_occurrences);

        const cursors = try aa.dupe(u32, refs_offsets[0..symbols.len]);
        const refs = try aa.alloc(RefLocation, total_occurrences);
        for (files, 0..) |file, file_idx| {
            const file_id: u32 = @intCast(file_idx);
            for (file.occurrences) |occ| {
                const pos_idx = cursors[occ.symbol_id];
                refs[pos_idx] = .{
                    .file_id = file_id,
                    .range = occ.range,
                };
                cursors[occ.symbol_id] = pos_idx + 1;
            }
        }

        var snapshot: Snapshot = .{
            .schema_version = schema_version,
            .files = files,
            .symbols = symbols,
            .refs_offsets = refs_offsets,
            .refs = refs,
            .truncated = false,
            .included_files = @intCast(files.len),
            .total_files = @intCast(files.len),
            .path_index = path_index,
        };
        try populateMaxEnds(aa, &snapshot);
        snapshot.arena = arena;
        return snapshot;
    }

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        if (self.arena) |*arena| {
            arena.deinit();
            self.arena = null;
            self.path_index = .empty;
            return;
        }
        self.path_index.deinit(allocator);
        if (self.max_ends.len > 0) allocator.free(self.max_ends);
        if (self.max_end_offsets.len > 0) allocator.free(self.max_end_offsets);
        if (self.refs.len > 0) allocator.free(self.refs);
        if (self.refs_offsets.len > 0) allocator.free(self.refs_offsets);
        for (self.symbols) |sym| {
            if (sym.name.len > 0) allocator.free(sym.name);
            if (sym.hover_md.len > 0) allocator.free(sym.hover_md);
        }
        if (self.symbols.len > 0) allocator.free(self.symbols);
        for (self.files) |file| {
            if (file.path.len > 0) allocator.free(file.path);
            if (file.occurrences.len > 0) allocator.free(file.occurrences);
        }
        if (self.files.len > 0) allocator.free(self.files);
    }

    pub fn findFileId(self: *const Snapshot, path: []const u8) ?u32 {
        if (self.path_index.count() > 0) {
            return self.path_index.get(path);
        }
        for (self.files, 0..) |file, i| {
            if (std.mem.eql(u8, file.path, path)) return @intCast(i);
        }
        return null;
    }

    pub fn queryOccurrence(self: *const Snapshot, file_id: u32, line: u32, col: u32) ?Occurrence {
        std.debug.assert(file_id < self.files.len);
        const occs = self.files[file_id].occurrences;
        if (occs.len == 0) return null;
        const pos: Pos = .{ .line = line, .col = col };

        if (self.max_end_offsets.len == self.files.len + 1) {
            const start = self.max_end_offsets[file_id];
            const end = self.max_end_offsets[file_id + 1];
            std.debug.assert(end - start == occs.len);
            const file_max_ends = self.max_ends[start..end];
            var best: ?Occurrence = null;
            searchTree(occs, file_max_ends, 0, occs.len, pos, &best);
            return best;
        }

        return searchFallback(occs, pos);
    }

    pub fn refsForSymbol(self: *const Snapshot, symbol_id: u32) []const RefLocation {
        std.debug.assert(symbol_id < self.symbols.len);
        if (self.refs_offsets.len <= symbol_id + 1) return &.{};
        const start = self.refs_offsets[symbol_id];
        const end = self.refs_offsets[symbol_id + 1];
        std.debug.assert(start <= end and end <= self.refs.len);
        return self.refs[start..end];
    }

    pub fn definition(
        self: *const Snapshot,
        allocator: std.mem.Allocator,
        path: []const u8,
        line: u32,
        col: u32,
    ) NavError!LocationsResult {
        if (line == 0 or col == 0) return .{};
        const file_id = self.findFileId(path) orelse return .{};
        const occ = self.queryOccurrence(file_id, line - 1, col - 1) orelse return .{};
        const sym = self.symbols[occ.symbol_id];
        if (sym.external) return .{};
        const def_file = sym.def_file orelse return .{};
        const def_range = sym.def_range orelse return .{};
        std.debug.assert(def_file < self.files.len);

        const locs = try allocator.alloc(Location, 1);
        errdefer allocator.free(locs);
        const duped_path = try allocator.dupe(u8, self.files[def_file].path);
        locs[0] = .{
            .path = duped_path,
            .start_line = def_range.start_line + 1,
            .start_col = def_range.start_col + 1,
            .end_line = def_range.end_line + 1,
            .end_col = def_range.end_col + 1,
            .external = false,
        };
        return .{ .locations = locs };
    }

    pub fn references(
        self: *const Snapshot,
        allocator: std.mem.Allocator,
        path: []const u8,
        line: u32,
        col: u32,
    ) NavError!LocationsResult {
        if (line == 0 or col == 0) return .{};
        const file_id = self.findFileId(path) orelse return .{};
        const occ = self.queryOccurrence(file_id, line - 1, col - 1) orelse return .{};
        const sym = self.symbols[occ.symbol_id];
        const sym_refs = self.refsForSymbol(occ.symbol_id);
        if (sym_refs.len == 0) return .{};

        const locs = try allocator.alloc(Location, sym_refs.len);
        var filled: usize = 0;
        errdefer {
            for (locs[0..filled]) |loc| allocator.free(loc.path);
            allocator.free(locs);
        }
        for (sym_refs, 0..) |ref, i| {
            std.debug.assert(ref.file_id < self.files.len);
            const duped_path = try allocator.dupe(u8, self.files[ref.file_id].path);
            locs[i] = .{
                .path = duped_path,
                .start_line = ref.range.start_line + 1,
                .start_col = ref.range.start_col + 1,
                .end_line = ref.range.end_line + 1,
                .end_col = ref.range.end_col + 1,
                .external = sym.external,
            };
            filled += 1;
        }
        return .{ .locations = locs };
    }

    pub fn hover(
        self: *const Snapshot,
        allocator: std.mem.Allocator,
        path: []const u8,
        line: u32,
        col: u32,
    ) NavError!HoverResult {
        if (line == 0 or col == 0) return .{};
        const file_id = self.findFileId(path) orelse return .{};
        const occ = self.queryOccurrence(file_id, line - 1, col - 1) orelse return .{};
        const sym = self.symbols[occ.symbol_id];

        const symbol_name = if (sym.name.len > 0) try allocator.dupe(u8, sym.name) else "";
        errdefer if (symbol_name.len > 0) allocator.free(symbol_name);
        const markdown = if (sym.hover_md.len > 0) try allocator.dupe(u8, sym.hover_md) else "";

        return .{
            .found = true,
            .symbol_name = symbol_name,
            .markdown = markdown,
            .external = sym.external,
            .range = .{
                .start_line = occ.range.start_line + 1,
                .start_col = occ.range.start_col + 1,
                .end_line = occ.range.end_line + 1,
                .end_col = occ.range.end_col + 1,
            },
        };
    }

    fn toWire(self: Snapshot) SnapshotWire {
        return .{
            .schema_version = self.schema_version,
            .files = self.files,
            .symbols = self.symbols,
            .refs_offsets = self.refs_offsets,
            .refs = self.refs,
            .truncated = self.truncated,
            .included_files = self.included_files,
            .total_files = self.total_files,
        };
    }

    pub fn jsonStringify(self: Snapshot, writer: anytype) !void {
        try writer.write(self.toWire());
    }

    pub fn writeJson(self: *const Snapshot, writer: *std.Io.Writer) !void {
        try std.json.Stringify.value(self.*, .{ .emit_null_optional_fields = true }, writer);
    }

    pub fn writeJsonAlloc(self: *const Snapshot, allocator: std.mem.Allocator) NavError![]u8 {
        validateSnapshotConst(self, null) catch return error.InvalidNavIndex;
        return std.json.Stringify.valueAlloc(allocator, self.*, .{ .emit_null_optional_fields = true }) catch error.OutOfMemory;
    }

    pub fn parseJsonAlloc(allocator: std.mem.Allocator, bytes: []const u8) NavError!Snapshot {
        if (bytes.len == 0 or bytes.len > max_document_bytes) return error.DocumentTooLarge;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        const wire = std.json.parseFromSliceLeaky(
            SnapshotWire,
            aa,
            bytes,
            .{ .allocate = .alloc_always },
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
        var snapshot = fromWire(wire);
        try validateAndPrepareSnapshot(aa, &snapshot, null);
        snapshot.arena = arena;
        return snapshot;
    }

    fn fromWire(wire: SnapshotWire) Snapshot {
        return .{
            .schema_version = wire.schema_version,
            .files = wire.files,
            .symbols = wire.symbols,
            .refs_offsets = wire.refs_offsets,
            .refs = wire.refs,
            .truncated = wire.truncated,
            .included_files = wire.included_files,
            .total_files = wire.total_files,
        };
    }
};

pub const DualBundle = struct {
    schema_version: u32 = schema_version,
    blobs: []const []const u8 = &.{},
    head: ?Snapshot = null,
    base: ?Snapshot = null,
    head_status: SideStatus = .{},
    base_status: SideStatus = .{},
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *DualBundle, allocator: std.mem.Allocator) void {
        if (self.arena) |*arena| {
            arena.deinit();
            self.arena = null;
            if (self.head) |*h| h.path_index = .empty;
            if (self.base) |*b| b.path_index = .empty;
            return;
        }
        if (self.head) |*h| h.deinit(allocator);
        if (self.base) |*b| b.deinit(allocator);
        for (self.blobs) |blob| {
            if (blob.len > 0) allocator.free(blob);
        }
        if (self.blobs.len > 0) allocator.free(self.blobs);
        if (self.head_status.message) |msg| {
            if (msg.len > 0) allocator.free(msg);
        }
        if (self.base_status.message) |msg| {
            if (msg.len > 0) allocator.free(msg);
        }
    }

    pub fn snapshotFor(self: *const DualBundle, side: Side) ?*const Snapshot {
        return switch (side) {
            .head => if (self.head) |*h| h else null,
            .base => if (self.base) |*b| b else null,
        };
    }

    pub fn blobFor(self: *const DualBundle, side: Side, path: []const u8) ?[]const u8 {
        const snapshot = self.snapshotFor(side) orelse return null;
        const file_id = snapshot.findFileId(path) orelse return null;
        const blob_id = snapshot.files[file_id].blob_id orelse return null;
        if (blob_id >= self.blobs.len) return null;
        return self.blobs[blob_id];
    }

    pub fn definition(
        self: *const DualBundle,
        allocator: std.mem.Allocator,
        side: Side,
        path: []const u8,
        line: u32,
        col: u32,
    ) NavError!LocationsResult {
        const snapshot = self.snapshotFor(side) orelse return .{};
        return snapshot.definition(allocator, path, line, col);
    }

    pub fn references(
        self: *const DualBundle,
        allocator: std.mem.Allocator,
        side: Side,
        path: []const u8,
        line: u32,
        col: u32,
    ) NavError!LocationsResult {
        const snapshot = self.snapshotFor(side) orelse return .{};
        return snapshot.references(allocator, path, line, col);
    }

    pub fn hover(
        self: *const DualBundle,
        allocator: std.mem.Allocator,
        side: Side,
        path: []const u8,
        line: u32,
        col: u32,
    ) NavError!HoverResult {
        const snapshot = self.snapshotFor(side) orelse return .{};
        return snapshot.hover(allocator, path, line, col);
    }

    fn toWire(self: DualBundle) DualBundleWire {
        return .{
            .schema_version = self.schema_version,
            .blobs = self.blobs,
            .head = if (self.head) |h| h.toWire() else null,
            .base = if (self.base) |b| b.toWire() else null,
            .head_status = self.head_status,
            .base_status = self.base_status,
        };
    }

    pub fn jsonStringify(self: DualBundle, writer: anytype) !void {
        try writer.write(self.toWire());
    }

    pub fn writeJson(self: *const DualBundle, writer: *std.Io.Writer) !void {
        try std.json.Stringify.value(self.*, .{ .emit_null_optional_fields = true }, writer);
    }

    pub fn writeJsonAlloc(self: *const DualBundle, allocator: std.mem.Allocator) NavError![]u8 {
        validateDualBundleConst(self) catch return error.InvalidNavIndex;
        return std.json.Stringify.valueAlloc(allocator, self.*, .{ .emit_null_optional_fields = true }) catch error.OutOfMemory;
    }

    pub fn parseJsonAlloc(allocator: std.mem.Allocator, bytes: []const u8) NavError!DualBundle {
        if (bytes.len == 0 or bytes.len > max_document_bytes) return error.DocumentTooLarge;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        const wire = std.json.parseFromSliceLeaky(
            DualBundleWire,
            aa,
            bytes,
            .{ .allocate = .alloc_always },
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidJson,
        };
        if (wire.schema_version != schema_version) return error.InvalidNavIndex;
        if (wire.blobs.len > max_records) return error.InvalidNavIndex;

        var bundle: DualBundle = .{
            .schema_version = wire.schema_version,
            .blobs = wire.blobs,
            .head = if (wire.head) |h| Snapshot.fromWire(h) else null,
            .base = if (wire.base) |b| Snapshot.fromWire(b) else null,
            .head_status = wire.head_status,
            .base_status = wire.base_status,
        };
        if (bundle.head) |*h| {
            try validateAndPrepareSnapshot(aa, h, bundle.blobs.len);
        }
        if (bundle.base) |*b| {
            try validateAndPrepareSnapshot(aa, b, bundle.blobs.len);
        }
        bundle.arena = arena;
        return bundle;
    }
};

fn validateDualBundleConst(bundle: *const DualBundle) NavError!void {
    if (bundle.schema_version != schema_version) return error.InvalidNavIndex;
    if (bundle.blobs.len > max_records) return error.InvalidNavIndex;
    if (bundle.head) |*h| try validateSnapshotConst(h, bundle.blobs.len);
    if (bundle.base) |*b| try validateSnapshotConst(b, bundle.blobs.len);
}

fn validateSnapshotConst(snapshot: *const Snapshot, blob_count: ?usize) NavError!void {
    if (snapshot.schema_version != schema_version) return error.InvalidNavIndex;
    if (snapshot.files.len > max_records or snapshot.symbols.len > max_records or snapshot.refs.len > max_records) {
        return error.InvalidNavIndex;
    }
    var total_occurrences: usize = 0;
    for (snapshot.files) |file| {
        if (file.path.len == 0) return error.InvalidNavIndex;
        if (file.blob_id) |bid| {
            if (blob_count) |count| {
                if (bid >= count) return error.InvalidNavIndex;
            }
        }
        if (file.occurrences.len > max_records) return error.InvalidNavIndex;
        total_occurrences += file.occurrences.len;
        if (total_occurrences > max_records) return error.InvalidNavIndex;
        for (file.occurrences, 0..) |occ, idx| {
            if (!validRange(occ.range) or occ.symbol_id >= snapshot.symbols.len) {
                return error.InvalidNavIndex;
            }
            if (idx > 0 and compareOccurrenceOrder(file.occurrences[idx - 1], occ) == .gt) {
                return error.InvalidNavIndex;
            }
        }
    }
    for (snapshot.symbols) |sym| {
        if (sym.def_file) |df| {
            if (df >= snapshot.files.len or sym.def_range == null) return error.InvalidNavIndex;
        }
        if (sym.def_range) |dr| {
            if (!validRange(dr) or sym.def_file == null) return error.InvalidNavIndex;
        }
        if (sym.external and sym.def_file != null) return error.InvalidNavIndex;
    }
    if (snapshot.symbols.len == 0) {
        if (snapshot.refs.len != 0) return error.InvalidNavIndex;
        if (snapshot.refs_offsets.len > 1) return error.InvalidNavIndex;
        if (snapshot.refs_offsets.len == 1 and snapshot.refs_offsets[0] != 0) return error.InvalidNavIndex;
    } else {
        if (snapshot.refs_offsets.len != snapshot.symbols.len + 1) return error.InvalidNavIndex;
        if (snapshot.refs_offsets[0] != 0) return error.InvalidNavIndex;
        for (0..snapshot.symbols.len) |i| {
            if (snapshot.refs_offsets[i] > snapshot.refs_offsets[i + 1]) return error.InvalidNavIndex;
        }
        if (snapshot.refs_offsets[snapshot.symbols.len] != snapshot.refs.len) return error.InvalidNavIndex;
    }
    for (snapshot.refs) |ref| {
        if (ref.file_id >= snapshot.files.len or !validRange(ref.range)) {
            return error.InvalidNavIndex;
        }
    }
}

fn validateAndPrepareSnapshot(
    arena_allocator: std.mem.Allocator,
    snapshot: *Snapshot,
    blob_count: ?usize,
) NavError!void {
    try validateSnapshotConst(snapshot, blob_count);
    var path_index: std.StringHashMapUnmanaged(u32) = .empty;
    try path_index.ensureTotalCapacity(arena_allocator, @intCast(snapshot.files.len));
    for (snapshot.files, 0..) |file, i| {
        const gop = path_index.getOrPutAssumeCapacity(file.path);
        if (gop.found_existing) return error.InvalidNavIndex;
        gop.value_ptr.* = @intCast(i);
    }
    snapshot.path_index = path_index;
    try populateMaxEnds(arena_allocator, snapshot);
}

fn populateMaxEnds(allocator: std.mem.Allocator, snapshot: *Snapshot) NavError!void {
    var total: usize = 0;
    for (snapshot.files) |file| total += file.occurrences.len;
    const offsets = try allocator.alloc(u32, snapshot.files.len + 1);
    const max_ends = try allocator.alloc(Pos, total);
    var cursor: u32 = 0;
    for (snapshot.files, 0..) |file, i| {
        offsets[i] = cursor;
        if (file.occurrences.len > 0) {
            const next_cursor = cursor + @as(u32, @intCast(file.occurrences.len));
            _ = fillMaxEnds(file.occurrences, max_ends[cursor..next_cursor], 0, file.occurrences.len);
            cursor = next_cursor;
        }
    }
    offsets[snapshot.files.len] = cursor;
    std.debug.assert(cursor == total);
    snapshot.max_end_offsets = offsets;
    snapshot.max_ends = max_ends;
}

fn fillMaxEnds(
    occurrences: []const Occurrence,
    max_ends: []Pos,
    lo: usize,
    hi: usize,
) Pos {
    std.debug.assert(lo < hi);
    std.debug.assert(hi <= occurrences.len);
    std.debug.assert(max_ends.len == occurrences.len);

    const mid = lo + (hi - lo) / 2;
    var max_end = endPos(occurrences[mid].range);
    if (lo < mid) {
        const left_max = fillMaxEnds(occurrences, max_ends, lo, mid);
        if (comparePos(left_max, max_end) == .gt) max_end = left_max;
    }
    if (mid + 1 < hi) {
        const right_max = fillMaxEnds(occurrences, max_ends, mid + 1, hi);
        if (comparePos(right_max, max_end) == .gt) max_end = right_max;
    }
    max_ends[mid] = max_end;
    return max_end;
}

fn searchTree(
    occurrences: []const Occurrence,
    max_ends: []const Pos,
    lo: usize,
    hi: usize,
    pos: Pos,
    best: *?Occurrence,
) void {
    if (lo >= hi) return;
    const mid = lo + (hi - lo) / 2;
    if (comparePos(max_ends[mid], pos) != .gt) return;

    const occ = occurrences[mid];
    if (comparePos(startPos(occ.range), pos) != .gt) {
        if (comparePos(pos, endPos(occ.range)) == .lt) {
            if (best.*) |current| {
                if (isTighterOccurrence(occ, current)) best.* = occ;
            } else {
                best.* = occ;
            }
        }
        if (mid + 1 < hi) {
            searchTree(occurrences, max_ends, mid + 1, hi, pos, best);
        }
    }
    if (lo < mid) {
        searchTree(occurrences, max_ends, lo, mid, pos, best);
    }
}

fn searchFallback(occurrences: []const Occurrence, pos: Pos) ?Occurrence {
    var lo: usize = 0;
    var hi: usize = occurrences.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (comparePos(startPos(occurrences[mid].range), pos) != .gt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    var best: ?Occurrence = null;
    var i: usize = lo;
    while (i > 0) {
        i -= 1;
        const occ = occurrences[i];
        if (containsPos(occ.range, pos)) {
            if (best) |current| {
                if (isTighterOccurrence(occ, current)) best = occ;
            } else {
                best = occ;
            }
        }
    }
    return best;
}

fn validRange(range: Range) bool {
    return range.start_line < range.end_line or
        (range.start_line == range.end_line and range.start_col <= range.end_col);
}

fn startPos(range: Range) Pos {
    return .{ .line = range.start_line, .col = range.start_col };
}

fn endPos(range: Range) Pos {
    return .{ .line = range.end_line, .col = range.end_col };
}

fn comparePos(a: Pos, b: Pos) std.math.Order {
    if (a.line != b.line) return std.math.order(a.line, b.line);
    return std.math.order(a.col, b.col);
}

fn containsPos(range: Range, pos: Pos) bool {
    return comparePos(startPos(range), pos) != .gt and comparePos(pos, endPos(range)) == .lt;
}

fn compareRangeOrder(a: Range, b: Range) std.math.Order {
    const start_cmp = comparePos(startPos(a), startPos(b));
    if (start_cmp != .eq) return start_cmp;
    return comparePos(endPos(a), endPos(b));
}

fn compareOccurrenceOrder(a: Occurrence, b: Occurrence) std.math.Order {
    const range_cmp = compareRangeOrder(a.range, b.range);
    if (range_cmp != .eq) return range_cmp;
    return std.math.order(a.symbol_id, b.symbol_id);
}

fn lessThanOccurrence(_: void, a: Occurrence, b: Occurrence) bool {
    return compareOccurrenceOrder(a, b) == .lt;
}

fn isTighterOccurrence(candidate: Occurrence, current: Occurrence) bool {
    const cand_lines = candidate.range.end_line - candidate.range.start_line;
    const curr_lines = current.range.end_line - current.range.start_line;
    if (cand_lines != curr_lines) return cand_lines < curr_lines;

    if (cand_lines == 0) {
        const cand_cols = candidate.range.end_col - candidate.range.start_col;
        const curr_cols = current.range.end_col - current.range.start_col;
        if (cand_cols != curr_cols) return cand_cols < curr_cols;
    } else {
        const start_cmp = comparePos(startPos(candidate.range), startPos(current.range));
        if (start_cmp != .eq) return start_cmp == .gt;
        const end_cmp = comparePos(endPos(candidate.range), endPos(current.range));
        if (end_cmp != .eq) return end_cmp == .lt;
    }

    if (candidate.is_definition != current.is_definition) {
        return candidate.is_definition;
    }
    return false;
}
