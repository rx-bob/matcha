const std = @import("std");
const nav_index = @import("nav_index.zig");
const nav_store = @import("nav_store.zig");

pub const default_budget_bytes: usize = 10 * 1024 * 1024;
const max_bfs_rounds: usize = 4;

pub const SliceError = nav_index.NavError || nav_store.ReadBlobError || error{
    BudgetTooSmall,
    InvalidBase64,
    InvalidGzip,
};

pub const DiffFile = struct {
    old_path: []const u8 = "",
    new_path: []const u8 = "",
};

pub const EmbeddedPayload = struct {
    payload_b64: []u8,
    compressed_bytes: usize,
    head_status: nav_index.SideStatus,
    base_status: nav_index.SideStatus,
    blob_count: usize,

    pub fn deinit(self: *EmbeddedPayload, allocator: std.mem.Allocator) void {
        allocator.free(self.payload_b64);
        if (self.head_status.message) |msg| {
            if (msg.len > 0) allocator.free(msg);
        }
        if (self.base_status.message) |msg| {
            if (msg.len > 0) allocator.free(msg);
        }
    }
};

const EncodedPayload = struct {
    payload_b64: []u8,
    compressed_bytes: usize,

    fn deinit(self: EncodedPayload, allocator: std.mem.Allocator) void {
        allocator.free(self.payload_b64);
    }
};

const BuiltPrefix = struct {
    encoded: EncodedPayload,
    head_status: nav_index.SideStatus,
    base_status: nav_index.SideStatus,
    blob_count: usize,
};

const QueueItem = struct {
    side: nav_index.Side,
    file_id: u32,
    hop: u32,
};

const AdmittedFile = struct {
    side: nav_index.Side,
    file_id: u32,
    hop: u32,
    blob_id: ?u32,
    est_bytes: usize,
};

const SelectedEntry = struct {
    file_id: u32,
    blob_id: ?u32,
};

const BlobPool = struct {
    blobs: std.ArrayList([]const u8) = .empty,
    next: std.ArrayList(u32) = .empty,
    buckets: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn intern(self: *BlobPool, allocator: std.mem.Allocator, content: []const u8) error{OutOfMemory}!u32 {
        const hash = std.hash.Wyhash.hash(0, content);
        var curr = self.buckets.get(hash);
        while (curr) |idx| {
            if (idx == std.math.maxInt(u32)) break;
            const existing = self.blobs.items[idx];
            if (existing.len == content.len and std.mem.eql(u8, existing, content)) {
                return idx;
            }
            curr = self.next.items[idx];
        }
        const new_id: u32 = @intCast(self.blobs.items.len);
        const duped = try allocator.dupe(u8, content);
        try self.blobs.append(allocator, duped);
        const prev_head = self.buckets.get(hash) orelse std.math.maxInt(u32);
        try self.next.append(allocator, prev_head);
        try self.buckets.put(allocator, hash, new_id);
        return new_id;
    }
};

const BfsState = struct {
    head_snapshot: ?*const nav_index.Snapshot,
    base_snapshot: ?*const nav_index.Snapshot,
    head_sha: ?[]const u8,
    base_sha: ?[]const u8,
    head_queued: []bool,
    base_queued: []bool,
    head_sym_counted: []bool,
    base_sym_counted: []bool,
    queue: std.ArrayList(QueueItem) = .empty,
    q_head: usize = 0,
    admitted: std.ArrayList(AdmittedFile) = .empty,
    blob_pool: BlobPool = .{},
    blob_counted: std.ArrayList(bool) = .empty,
    uncompressed_estimate: usize = 256,
    head_admitted_count: usize = 0,
    base_admitted_count: usize = 0,
    head_fallback_cursor: u32 = 0,
    base_fallback_cursor: u32 = 0,

    fn hasMoreFiles(self: *const BfsState) bool {
        const head_total = if (self.head_snapshot) |s| s.files.len else 0;
        const base_total = if (self.base_snapshot) |s| s.files.len else 0;
        return self.head_admitted_count < head_total or self.base_admitted_count < base_total;
    }
};

pub fn buildEmbeddedPayloadAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    base_sha: ?[]const u8,
    head_sha: ?[]const u8,
    diff_files: []const DiffFile,
    base_snapshot: ?*const nav_index.Snapshot,
    head_snapshot: ?*const nav_index.Snapshot,
    budget_bytes: usize,
) SliceError!EmbeddedPayload {
    if (budget_bytes == 0) return error.BudgetTooSmall;
    if (base_sha) |sha| {
        if (!nav_store.validSha(sha)) return error.InvalidSha;
    }
    if (head_sha) |sha| {
        if (!nav_store.validSha(sha)) return error.InvalidSha;
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const head_file_count = if (head_snapshot) |s| s.files.len else 0;
    const base_file_count = if (base_snapshot) |s| s.files.len else 0;
    const head_sym_count = if (head_snapshot) |s| s.symbols.len else 0;
    const base_sym_count = if (base_snapshot) |s| s.symbols.len else 0;

    const head_queued = try aa.alloc(bool, head_file_count);
    @memset(head_queued, false);
    const base_queued = try aa.alloc(bool, base_file_count);
    @memset(base_queued, false);
    const head_sym_counted = try aa.alloc(bool, head_sym_count);
    @memset(head_sym_counted, false);
    const base_sym_counted = try aa.alloc(bool, base_sym_count);
    @memset(base_sym_counted, false);

    var state: BfsState = .{
        .head_snapshot = head_snapshot,
        .base_snapshot = base_snapshot,
        .head_sha = head_sha,
        .base_sha = base_sha,
        .head_queued = head_queued,
        .base_queued = base_queued,
        .head_sym_counted = head_sym_counted,
        .base_sym_counted = base_sym_counted,
    };

    try seedDiffFiles(aa, &state, diff_files);

    var uncompressed_limit = @min(
        nav_index.max_document_bytes,
        (budget_bytes *| 4) +| 32 * 1024,
    );
    var prev_good_k: usize = 0;

    var round: usize = 0;
    while (round < max_bfs_rounds) : (round += 1) {
        try advanceBfs(allocator, aa, io, repo_root, &state, uncompressed_limit);
        const k = state.admitted.items.len;
        const built = try buildAndEncodePrefixAlloc(
            allocator,
            state.admitted.items[0..k],
            &state.blob_pool,
            base_snapshot,
            head_snapshot,
        );

        if (built.encoded.payload_b64.len > budget_bytes) {
            built.encoded.deinit(allocator);
            if (k == 0) return error.BudgetTooSmall;
            return shrinkToFitAlloc(
                allocator,
                &state,
                prev_good_k,
                k,
                budget_bytes,
            );
        }

        if (!state.hasMoreFiles() or
            round + 1 >= max_bfs_rounds or
            built.encoded.payload_b64.len >= (budget_bytes * 85) / 100 or
            state.uncompressed_estimate >= nav_index.max_document_bytes)
        {
            std.debug.assert(built.encoded.payload_b64.len <= budget_bytes);
            std.debug.assert(built.encoded.compressed_bytes <= built.encoded.payload_b64.len);
            std.debug.assert(built.head_status.included_files <= built.head_status.total_files);
            std.debug.assert(built.base_status.included_files <= built.base_status.total_files);
            return .{
                .payload_b64 = built.encoded.payload_b64,
                .compressed_bytes = built.encoded.compressed_bytes,
                .head_status = built.head_status,
                .base_status = built.base_status,
                .blob_count = built.blob_count,
            };
        }

        prev_good_k = k;
        const encoded_len = @max(built.encoded.payload_b64.len, 1);
        const observed_ratio = std.math.clamp(
            @max(state.uncompressed_estimate / encoded_len, 2),
            2,
            32,
        );
        const remaining_budget = budget_bytes - built.encoded.payload_b64.len;
        const extra_uncompressed = @max(remaining_budget *| observed_ratio, 32 * 1024);
        uncompressed_limit = @min(
            nav_index.max_document_bytes,
            state.uncompressed_estimate +| extra_uncompressed,
        );
        built.encoded.deinit(allocator);
    }

    unreachable;
}

pub fn gzipCompressAlloc(allocator: std.mem.Allocator, input: []const u8) SliceError![]u8 {
    var out_aw: std.Io.Writer.Allocating = try .initCapacity(allocator, 4096);
    errdefer out_aw.deinit();

    const window_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window_buf);

    const comp = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(comp);

    comp.* = std.compress.flate.Compress.init(&out_aw.writer, window_buf, .gzip, .default) catch {
        return error.OutOfMemory;
    };
    comp.writer.writeAll(input) catch return error.OutOfMemory;
    comp.finish() catch return error.OutOfMemory;

    return out_aw.toOwnedSlice();
}

pub fn encodeDualBundleAlloc(
    allocator: std.mem.Allocator,
    bundle: *const nav_index.DualBundle,
) SliceError!EncodedPayload {
    const json_bytes = try bundle.writeJsonAlloc(allocator);
    defer allocator.free(json_bytes);

    const gz_bytes = try gzipCompressAlloc(allocator, json_bytes);
    defer allocator.free(gz_bytes);

    const b64_len = std.base64.standard.Encoder.calcSize(gz_bytes.len);
    const b64 = try allocator.alloc(u8, b64_len);
    const written = std.base64.standard.Encoder.encode(b64, gz_bytes);
    std.debug.assert(written.len == b64_len);

    return .{
        .payload_b64 = b64,
        .compressed_bytes = gz_bytes.len,
    };
}

pub fn decodeEmbeddedPayloadAlloc(
    allocator: std.mem.Allocator,
    payload_b64: []const u8,
) SliceError!nav_index.DualBundle {
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(payload_b64) catch {
        return error.InvalidBase64;
    };
    const gz_bytes = try allocator.alloc(u8, decoded_len);
    defer allocator.free(gz_bytes);

    std.base64.standard.Decoder.decode(gz_bytes, payload_b64) catch {
        return error.InvalidBase64;
    };

    var in_reader: std.Io.Reader = .fixed(gz_bytes);
    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    defer out_aw.deinit();

    var decompress: std.compress.flate.Decompress = .init(&in_reader, .gzip, &.{});
    while (true) {
        _ = decompress.reader.stream(&out_aw.writer, .limited(64 * 1024)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return error.InvalidGzip,
        };
        if (out_aw.writer.end > nav_index.max_document_bytes) {
            return error.DocumentTooLarge;
        }
    }
    if (decompress.err != null) return error.InvalidGzip;

    return nav_index.DualBundle.parseJsonAlloc(allocator, out_aw.written());
}

fn shrinkToFitAlloc(
    allocator: std.mem.Allocator,
    state: *const BfsState,
    known_good_k: usize,
    bad_k: usize,
    budget_bytes: usize,
) SliceError!EmbeddedPayload {
    std.debug.assert(bad_k <= state.admitted.items.len);
    std.debug.assert(known_good_k < bad_k);

    var best = try buildAndEncodePrefixAlloc(
        allocator,
        state.admitted.items[0..known_good_k],
        &state.blob_pool,
        state.base_snapshot,
        state.head_snapshot,
    );
    errdefer best.encoded.deinit(allocator);

    if (best.encoded.payload_b64.len > budget_bytes) {
        return error.BudgetTooSmall;
    }

    var lo: usize = known_good_k + 1;
    var hi: usize = bad_k - 1;
    while (lo <= hi) {
        const mid = lo + (hi - lo) / 2;
        const candidate = try buildAndEncodePrefixAlloc(
            allocator,
            state.admitted.items[0..mid],
            &state.blob_pool,
            state.base_snapshot,
            state.head_snapshot,
        );
        if (candidate.encoded.payload_b64.len <= budget_bytes) {
            best.encoded.deinit(allocator);
            best = candidate;
            lo = mid + 1;
        } else {
            candidate.encoded.deinit(allocator);
            if (mid == 0) break;
            hi = mid - 1;
        }
    }

    std.debug.assert(best.encoded.payload_b64.len <= budget_bytes);
    std.debug.assert(best.encoded.compressed_bytes <= best.encoded.payload_b64.len);
    std.debug.assert(best.head_status.included_files <= best.head_status.total_files);
    std.debug.assert(best.base_status.included_files <= best.base_status.total_files);

    return .{
        .payload_b64 = best.encoded.payload_b64,
        .compressed_bytes = best.encoded.compressed_bytes,
        .head_status = best.head_status,
        .base_status = best.base_status,
        .blob_count = best.blob_count,
    };
}

fn seedDiffFiles(
    aa: std.mem.Allocator,
    state: *BfsState,
    diff_files: []const DiffFile,
) error{OutOfMemory}!void {
    for (diff_files) |df| {
        if (state.head_snapshot) |snap| {
            if (df.new_path.len > 0) {
                if (snap.findFileId(df.new_path)) |fid| {
                    if (!state.head_queued[fid]) {
                        state.head_queued[fid] = true;
                        try state.queue.append(aa, .{ .side = .head, .file_id = fid, .hop = 0 });
                    }
                }
            }
        }
        if (state.base_snapshot) |snap| {
            if (df.old_path.len > 0) {
                if (snap.findFileId(df.old_path)) |fid| {
                    if (!state.base_queued[fid]) {
                        state.base_queued[fid] = true;
                        try state.queue.append(aa, .{ .side = .base, .file_id = fid, .hop = 0 });
                    }
                }
            }
        }
    }
}

fn seedNextUnvisitedFile(aa: std.mem.Allocator, state: *BfsState) error{OutOfMemory}!bool {
    if (state.head_snapshot) |snap| {
        while (state.head_fallback_cursor < snap.files.len) {
            const fid = state.head_fallback_cursor;
            state.head_fallback_cursor += 1;
            if (!state.head_queued[fid]) {
                state.head_queued[fid] = true;
                try state.queue.append(aa, .{ .side = .head, .file_id = fid, .hop = 1 });
                return true;
            }
        }
    }
    if (state.base_snapshot) |snap| {
        while (state.base_fallback_cursor < snap.files.len) {
            const fid = state.base_fallback_cursor;
            state.base_fallback_cursor += 1;
            if (!state.base_queued[fid]) {
                state.base_queued[fid] = true;
                try state.queue.append(aa, .{ .side = .base, .file_id = fid, .hop = 1 });
                return true;
            }
        }
    }
    return false;
}

fn advanceBfs(
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    state: *BfsState,
    uncompressed_limit: usize,
) SliceError!void {
    while (true) {
        if (state.q_head >= state.queue.items.len) {
            if (!try seedNextUnvisitedFile(aa, state)) break;
        }
        const item = state.queue.items[state.q_head];
        const snap = switch (item.side) {
            .head => state.head_snapshot.?,
            .base => state.base_snapshot.?,
        };
        const sha_opt = switch (item.side) {
            .head => state.head_sha,
            .base => state.base_sha,
        };
        const sym_counted = switch (item.side) {
            .head => state.head_sym_counted,
            .base => state.base_sym_counted,
        };
        const file = snap.files[item.file_id];
        const nav_est = estimateFileNavBytes(snap, file, sym_counted);
        if (item.hop > 0 and state.uncompressed_estimate +| nav_est > uncompressed_limit) {
            break;
        }
        if (state.uncompressed_estimate >= nav_index.max_document_bytes) {
            break;
        }
        state.q_head += 1;

        var blob_id: ?u32 = null;
        var blob_est: usize = 0;
        if (sha_opt) |sha| {
            const maybe_src = nav_store.readGitBlob(allocator, io, repo_root, sha, file.path) catch |err| switch (err) {
                error.SourceNotFound, error.BinaryFile => null,
                else => |e| return e,
            };
            if (maybe_src) |src| {
                defer src.deinit(allocator);
                const bid = try state.blob_pool.intern(aa, src.content);
                blob_id = bid;
                while (state.blob_counted.items.len <= bid) {
                    try state.blob_counted.append(aa, false);
                }
                if (!state.blob_counted.items[bid]) {
                    state.blob_counted.items[bid] = true;
                    blob_est = src.content.len + 16;
                }
            }
        }

        const total_est = nav_est +| blob_est;
        try state.admitted.append(aa, .{
            .side = item.side,
            .file_id = item.file_id,
            .hop = item.hop,
            .blob_id = blob_id,
            .est_bytes = total_est,
        });
        switch (item.side) {
            .head => state.head_admitted_count += 1,
            .base => state.base_admitted_count += 1,
        }
        state.uncompressed_estimate +|= total_est;
        try enqueueNeighbors(aa, state, item.side, snap, file, item.hop);

        if (item.hop > 0 and state.uncompressed_estimate >= uncompressed_limit) {
            break;
        }
    }
}

fn estimateFileNavBytes(
    snap: *const nav_index.Snapshot,
    file: nav_index.FileIndex,
    sym_counted: []bool,
) usize {
    var bytes: usize = file.path.len + 64 + file.occurrences.len * 96;
    for (file.occurrences) |occ| {
        if (!sym_counted[occ.symbol_id]) {
            sym_counted[occ.symbol_id] = true;
            const sym = snap.symbols[occ.symbol_id];
            bytes += sym.name.len + sym.hover_md.len + 64;
        }
    }
    return bytes;
}

fn enqueueNeighbors(
    aa: std.mem.Allocator,
    state: *BfsState,
    side: nav_index.Side,
    snap: *const nav_index.Snapshot,
    file: nav_index.FileIndex,
    hop: u32,
) error{OutOfMemory}!void {
    const queued = switch (side) {
        .head => state.head_queued,
        .base => state.base_queued,
    };
    for (file.occurrences) |occ| {
        const sym = snap.symbols[occ.symbol_id];
        const def_file = sym.def_file orelse continue;
        std.debug.assert(def_file < queued.len);
        if (!queued[def_file]) {
            queued[def_file] = true;
            try state.queue.append(aa, .{
                .side = side,
                .file_id = def_file,
                .hop = hop + 1,
            });
        }
    }
}

fn buildAndEncodePrefixAlloc(
    allocator: std.mem.Allocator,
    admitted: []const AdmittedFile,
    blob_pool: *const BlobPool,
    base_snapshot: ?*const nav_index.Snapshot,
    head_snapshot: ?*const nav_index.Snapshot,
) SliceError!BuiltPrefix {
    var iter_arena = std.heap.ArenaAllocator.init(allocator);
    defer iter_arena.deinit();
    const ia = iter_arena.allocator();

    const blob_remap = try ia.alloc(?u32, blob_pool.blobs.items.len);
    @memset(blob_remap, null);
    var compact_blobs: std.ArrayList([]const u8) = .empty;

    var head_selected: std.ArrayList(SelectedEntry) = .empty;
    var base_selected: std.ArrayList(SelectedEntry) = .empty;

    for (admitted) |item| {
        var remapped_bid: ?u32 = null;
        if (item.blob_id) |bid| {
            if (blob_remap[bid]) |existing| {
                remapped_bid = existing;
            } else {
                const compact_id: u32 = @intCast(compact_blobs.items.len);
                blob_remap[bid] = compact_id;
                try compact_blobs.append(ia, blob_pool.blobs.items[bid]);
                remapped_bid = compact_id;
            }
        }
        const entry: SelectedEntry = .{
            .file_id = item.file_id,
            .blob_id = remapped_bid,
        };
        switch (item.side) {
            .head => try head_selected.append(ia, entry),
            .base => try base_selected.append(ia, entry),
        }
    }

    var head_pruned: ?nav_index.Snapshot = if (head_snapshot) |snap|
        try pruneSnapshotAlloc(ia, snap, head_selected.items)
    else
        null;
    defer if (head_pruned) |*h| h.deinit(ia);

    var base_pruned: ?nav_index.Snapshot = if (base_snapshot) |snap|
        try pruneSnapshotAlloc(ia, snap, base_selected.items)
    else
        null;
    defer if (base_pruned) |*b| b.deinit(ia);

    const head_status = computeStatus(head_snapshot, head_pruned);
    const base_status = computeStatus(base_snapshot, base_pruned);

    const bundle: nav_index.DualBundle = .{
        .schema_version = nav_index.schema_version,
        .blobs = compact_blobs.items,
        .head = head_pruned,
        .base = base_pruned,
        .head_status = head_status,
        .base_status = base_status,
    };

    const encoded = try encodeDualBundleAlloc(allocator, &bundle);
    return .{
        .encoded = encoded,
        .head_status = head_status,
        .base_status = base_status,
        .blob_count = compact_blobs.items.len,
    };
}

fn pruneSnapshotAlloc(
    allocator: std.mem.Allocator,
    orig: *const nav_index.Snapshot,
    selected_unsorted: []const SelectedEntry,
) nav_index.NavError!nav_index.Snapshot {
    const selected = try allocator.dupe(SelectedEntry, selected_unsorted);
    defer allocator.free(selected);
    std.mem.sort(SelectedEntry, selected, {}, lessThanSelectedEntry);

    const file_remap = try allocator.alloc(?u32, orig.files.len);
    defer allocator.free(file_remap);
    @memset(file_remap, null);

    for (selected, 0..) |entry, new_idx| {
        std.debug.assert(entry.file_id < orig.files.len);
        std.debug.assert(file_remap[entry.file_id] == null);
        file_remap[entry.file_id] = @intCast(new_idx);
    }

    const sym_remap = try allocator.alloc(?u32, orig.symbols.len);
    defer allocator.free(sym_remap);
    @memset(sym_remap, null);

    var used_sym_ids: std.ArrayList(u32) = .empty;
    defer used_sym_ids.deinit(allocator);

    for (selected) |entry| {
        const orig_file = orig.files[entry.file_id];
        for (orig_file.occurrences) |occ| {
            std.debug.assert(occ.symbol_id < orig.symbols.len);
            if (sym_remap[occ.symbol_id] == null) {
                const new_sym_id: u32 = @intCast(used_sym_ids.items.len);
                sym_remap[occ.symbol_id] = new_sym_id;
                try used_sym_ids.append(allocator, occ.symbol_id);
            }
        }
    }

    const file_inputs = try allocator.alloc(nav_index.FileInput, selected.len);
    var filled_files: usize = 0;
    defer {
        for (file_inputs[0..filled_files]) |fi| {
            if (fi.occurrences.len > 0) allocator.free(fi.occurrences);
        }
        allocator.free(file_inputs);
    }

    for (selected, 0..) |entry, new_idx| {
        const orig_file = orig.files[entry.file_id];
        const remapped_occs = try allocator.alloc(nav_index.Occurrence, orig_file.occurrences.len);
        for (orig_file.occurrences, 0..) |occ, j| {
            const new_sym_id = sym_remap[occ.symbol_id].?;
            remapped_occs[j] = .{
                .range = occ.range,
                .symbol_id = new_sym_id,
                .is_definition = occ.is_definition,
            };
        }
        file_inputs[new_idx] = .{
            .path = orig_file.path,
            .blob_id = entry.blob_id,
            .occurrences = remapped_occs,
        };
        filled_files += 1;
    }

    const symbol_inputs = try allocator.alloc(nav_index.Symbol, used_sym_ids.items.len);
    defer allocator.free(symbol_inputs);

    for (used_sym_ids.items, 0..) |old_sym_id, new_idx| {
        const orig_sym = orig.symbols[old_sym_id];
        const remapped_def_file: ?u32 = if (orig_sym.def_file) |df| file_remap[df] else null;
        symbol_inputs[new_idx] = .{
            .name = orig_sym.name,
            .hover_md = orig_sym.hover_md,
            .external = orig_sym.external,
            .def_file = remapped_def_file,
            .def_range = if (remapped_def_file != null) orig_sym.def_range else null,
        };
    }

    var pruned = try nav_index.Snapshot.buildAlloc(allocator, file_inputs, symbol_inputs);
    pruned.truncated = selected.len < orig.files.len;
    pruned.included_files = @intCast(selected.len);
    pruned.total_files = @intCast(orig.files.len);
    return pruned;
}

fn lessThanSelectedEntry(_: void, a: SelectedEntry, b: SelectedEntry) bool {
    return a.file_id < b.file_id;
}

fn computeStatus(
    orig_opt: ?*const nav_index.Snapshot,
    pruned_opt: ?nav_index.Snapshot,
) nav_index.SideStatus {
    const orig = orig_opt orelse return .{
        .state = .unavailable,
        .truncated = false,
        .included_files = 0,
        .total_files = 0,
    };
    const total: u32 = @intCast(orig.files.len);
    const pruned = pruned_opt orelse return .{
        .state = if (total == 0) .ready else .sliced,
        .truncated = total > 0,
        .included_files = 0,
        .total_files = total,
    };
    const included: u32 = @intCast(pruned.files.len);
    const truncated = included < total;
    return .{
        .state = if (truncated) .sliced else .ready,
        .truncated = truncated,
        .included_files = included,
        .total_files = total,
    };
}
