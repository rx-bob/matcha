const std = @import("std");
const nav_index = @import("nav_index.zig");
const scip_proto = @import("scip_proto.zig");

pub const CompileError = scip_proto.DecodeError || nav_index.NavError;

const SymbolMetadata = struct {
    display_name: []const u8 = "",
    sig_language: []const u8 = "",
    sig_text: []const u8 = "",
    doc_language: []const u8 = "",
    documentation: []const []const u8 = &.{},
};

const SymbolEntry = struct {
    raw_symbol: []const u8,
    meta: SymbolMetadata = .{},
    override_docs: []const []const u8 = &.{},
    override_is_def: bool = false,
    occ_doc_language: []const u8 = "",
    external: bool = true,
    def_file: ?u32 = null,
    def_range: ?nav_index.Range = null,
    def_is_forward: bool = false,
};

const FileEntry = struct {
    path: []const u8,
    occurrences: std.ArrayList(nav_index.Occurrence) = .empty,
};

pub fn compileScipAlloc(
    allocator: std.mem.Allocator,
    scip_bytes: []const u8,
) CompileError!nav_index.Snapshot {
    var index = try scip_proto.decodeIndexAlloc(allocator, scip_bytes);
    defer index.deinit(allocator);
    return compileIndexAlloc(allocator, index);
}

fn compileIndexAlloc(
    allocator: std.mem.Allocator,
    index: scip_proto.Index,
) nav_index.NavError!nav_index.Snapshot {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    var global_meta: std.StringHashMapUnmanaged(SymbolMetadata) = .empty;
    for (index.documents) |doc| {
        for (doc.symbols) |info| {
            if (info.symbol.len == 0 or isLocalSymbol(info.symbol)) continue;
            try mergeSymbolMetadata(aa, &global_meta, info, doc.language);
        }
    }
    for (index.external_symbols) |info| {
        if (info.symbol.len == 0 or isLocalSymbol(info.symbol)) continue;
        try mergeSymbolMetadata(aa, &global_meta, info, "");
    }

    var files: std.ArrayList(FileEntry) = .empty;
    var file_map: std.StringHashMapUnmanaged(u32) = .empty;
    var symbols: std.ArrayList(SymbolEntry) = .empty;
    var global_symbol_map: std.StringHashMapUnmanaged(u32) = .empty;
    var local_meta: std.StringHashMapUnmanaged(SymbolMetadata) = .empty;
    var local_symbol_map: std.StringHashMapUnmanaged(u32) = .empty;

    for (index.documents) |doc| {
        const norm_path = try normalizePathAlloc(aa, doc.relative_path);
        if (norm_path.len == 0) continue;

        const file_id = try getOrCreateFileId(aa, &files, &file_map, norm_path);

        local_meta.clearRetainingCapacity();
        local_symbol_map.clearRetainingCapacity();
        for (doc.symbols) |info| {
            if (!isLocalSymbol(info.symbol)) continue;
            try mergeSymbolMetadata(aa, &local_meta, info, doc.language);
        }

        for (doc.occurrences) |occ| {
            if (occ.symbol.len == 0) continue;

            const is_local = isLocalSymbol(occ.symbol);
            const sym_map = if (is_local) &local_symbol_map else &global_symbol_map;
            const meta_map = if (is_local) &local_meta else &global_meta;
            const symbol_id = try getOrCreateSymbolId(aa, &symbols, sym_map, meta_map, occ.symbol);

            var entry = &symbols.items[symbol_id];
            if (entry.occ_doc_language.len == 0 and doc.language.len > 0) {
                entry.occ_doc_language = doc.language;
            }
            if (occ.override_documentation.len > 0) {
                if (entry.override_docs.len == 0 or (occ.isDefinition() and !entry.override_is_def)) {
                    entry.override_docs = occ.override_documentation;
                    entry.override_is_def = occ.isDefinition();
                }
            }
            if (occ.isDefinition()) {
                const is_forward = (occ.symbol_roles & scip_proto.SymbolRole.forward_definition) != 0;
                if (entry.external or (entry.def_is_forward and !is_forward)) {
                    entry.external = false;
                    entry.def_file = file_id;
                    entry.def_range = occ.range;
                    entry.def_is_forward = is_forward;
                }
            }

            try files.items[file_id].occurrences.append(aa, .{
                .range = occ.range,
                .symbol_id = symbol_id,
                .is_definition = occ.isDefinition(),
            });
        }
    }

    const files_input = try aa.alloc(nav_index.FileInput, files.items.len);
    for (files.items, 0..) |file_entry, i| {
        const deduped = deduplicateOccurrences(file_entry.occurrences.items);
        files_input[i] = .{
            .path = file_entry.path,
            .blob_id = null,
            .occurrences = deduped,
        };
    }

    const symbols_input = try aa.alloc(nav_index.Symbol, symbols.items.len);
    for (symbols.items, 0..) |sb, i| {
        const name = if (sb.meta.display_name.len > 0)
            sb.meta.display_name
        else
            extractDisplayName(sb.raw_symbol);
        std.debug.assert(name.len > 0);
        const lang = if (sb.meta.sig_language.len > 0)
            sb.meta.sig_language
        else if (sb.meta.doc_language.len > 0)
            sb.meta.doc_language
        else
            sb.occ_doc_language;
        const doc_lines = if (sb.meta.documentation.len > 0)
            sb.meta.documentation
        else
            sb.override_docs;
        const hover_md = try formatHoverMarkdownAlloc(aa, lang, sb.meta.sig_text, doc_lines);
        symbols_input[i] = .{
            .name = name,
            .hover_md = hover_md,
            .external = sb.external,
            .def_file = sb.def_file,
            .def_range = sb.def_range,
        };
    }

    return nav_index.Snapshot.buildAlloc(allocator, files_input, symbols_input);
}

fn isLocalSymbol(symbol: []const u8) bool {
    return std.mem.startsWith(u8, symbol, "local ");
}

fn getOrCreateFileId(
    aa: std.mem.Allocator,
    files: *std.ArrayList(FileEntry),
    file_map: *std.StringHashMapUnmanaged(u32),
    norm_path: []const u8,
) nav_index.NavError!u32 {
    std.debug.assert(norm_path.len > 0);
    const gop = try file_map.getOrPut(aa, norm_path);
    if (gop.found_existing) return gop.value_ptr.*;
    if (files.items.len >= nav_index.max_records) return error.InvalidNavIndex;
    const file_id: u32 = @intCast(files.items.len);
    try files.append(aa, .{ .path = norm_path });
    gop.value_ptr.* = file_id;
    return file_id;
}

fn getOrCreateSymbolId(
    aa: std.mem.Allocator,
    symbols: *std.ArrayList(SymbolEntry),
    sym_map: *std.StringHashMapUnmanaged(u32),
    meta_map: *const std.StringHashMapUnmanaged(SymbolMetadata),
    raw_symbol: []const u8,
) nav_index.NavError!u32 {
    std.debug.assert(raw_symbol.len > 0);
    const gop = try sym_map.getOrPut(aa, raw_symbol);
    if (gop.found_existing) return gop.value_ptr.*;
    if (symbols.items.len >= nav_index.max_records) return error.InvalidNavIndex;
    const symbol_id: u32 = @intCast(symbols.items.len);
    try symbols.append(aa, .{
        .raw_symbol = raw_symbol,
        .meta = meta_map.get(raw_symbol) orelse .{},
    });
    gop.value_ptr.* = symbol_id;
    return symbol_id;
}

fn mergeSymbolMetadata(
    aa: std.mem.Allocator,
    map: *std.StringHashMapUnmanaged(SymbolMetadata),
    info: scip_proto.SymbolInformation,
    doc_language: []const u8,
) nav_index.NavError!void {
    std.debug.assert(info.symbol.len > 0);
    const gop = try map.getOrPut(aa, info.symbol);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{};
    }
    var meta = gop.value_ptr;
    if (meta.display_name.len == 0 and info.display_name.len > 0) {
        meta.display_name = info.display_name;
    }
    if (info.signature_documentation) |sig| {
        if (sig.text.len > 0) {
            if (meta.sig_text.len == 0) {
                meta.sig_text = sig.text;
                meta.sig_language = sig.language;
            } else if (meta.sig_language.len == 0 and sig.language.len > 0) {
                meta.sig_language = sig.language;
            }
        }
    }
    if (meta.doc_language.len == 0 and doc_language.len > 0) {
        meta.doc_language = doc_language;
    }
    if (meta.documentation.len == 0 and info.documentation.len > 0) {
        meta.documentation = info.documentation;
    }
}

fn normalizePathAlloc(aa: std.mem.Allocator, raw_path: []const u8) nav_index.NavError![]const u8 {
    if (raw_path.len == 0) return "";
    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, raw_path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segments.items.len > 0 and !std.mem.eql(u8, segments.items[segments.items.len - 1], "..")) {
                _ = segments.pop();
            } else {
                try segments.append(aa, seg);
            }
            continue;
        }
        try segments.append(aa, seg);
    }
    if (segments.items.len == 0) return "";
    var total_len: usize = segments.items.len - 1;
    for (segments.items) |seg| total_len += seg.len;
    const out = try aa.alloc(u8, total_len);
    var cursor: usize = 0;
    for (segments.items, 0..) |seg, idx| {
        if (idx > 0) {
            out[cursor] = '/';
            cursor += 1;
        }
        @memcpy(out[cursor .. cursor + seg.len], seg);
        cursor += seg.len;
    }
    std.debug.assert(cursor == total_len);
    return out;
}

fn deduplicateOccurrences(occs: []nav_index.Occurrence) []const nav_index.Occurrence {
    if (occs.len <= 1) return occs;
    std.mem.sort(nav_index.Occurrence, occs, {}, lessThanOccurrence);
    var write_idx: usize = 1;
    for (occs[1..]) |occ| {
        const prev = &occs[write_idx - 1];
        if (sameRangeAndSymbol(prev.*, occ)) {
            prev.is_definition = prev.is_definition or occ.is_definition;
        } else {
            occs[write_idx] = occ;
            write_idx += 1;
        }
    }
    return occs[0..write_idx];
}

fn sameRangeAndSymbol(a: nav_index.Occurrence, b: nav_index.Occurrence) bool {
    return a.symbol_id == b.symbol_id and
        a.range.start_line == b.range.start_line and
        a.range.start_col == b.range.start_col and
        a.range.end_line == b.range.end_line and
        a.range.end_col == b.range.end_col;
}

fn lessThanOccurrence(_: void, a: nav_index.Occurrence, b: nav_index.Occurrence) bool {
    if (a.range.start_line != b.range.start_line) return a.range.start_line < b.range.start_line;
    if (a.range.start_col != b.range.start_col) return a.range.start_col < b.range.start_col;
    if (a.range.end_line != b.range.end_line) return a.range.end_line < b.range.end_line;
    if (a.range.end_col != b.range.end_col) return a.range.end_col < b.range.end_col;
    return a.symbol_id < b.symbol_id;
}

fn extractDisplayName(raw_symbol: []const u8) []const u8 {
    std.debug.assert(raw_symbol.len > 0);
    if (isLocalSymbol(raw_symbol)) return raw_symbol;

    var desc = raw_symbol;
    if (lastSpaceOutsideBackticks(raw_symbol)) |space_idx| {
        const tail = raw_symbol[space_idx + 1 ..];
        if (tail.len > 0) desc = tail;
    }

    while (desc.len > 0) {
        const last = desc[desc.len - 1];
        if (last == '/' or last == '#' or last == ':') {
            desc = desc[0 .. desc.len - 1];
        } else {
            break;
        }
    }

    if (desc.len > 0 and desc[desc.len - 1] == '.') {
        desc = desc[0 .. desc.len - 1];
        if (desc.len > 0 and desc[desc.len - 1] == ')') {
            if (findMatchingOpenParen(desc)) |open_idx| {
                if (open_idx > 0 and !isDescriptorSep(desc[open_idx - 1])) {
                    desc = desc[0..open_idx];
                }
            }
        }
    }

    while (desc.len > 0) {
        const last = desc[desc.len - 1];
        if (last == '/' or last == '#' or last == ':') {
            desc = desc[0 .. desc.len - 1];
        } else {
            break;
        }
    }

    var seg = desc;
    if (lastSepOutsideBackticks(desc)) |sep_idx| {
        if (sep_idx + 1 < desc.len) {
            seg = desc[sep_idx + 1 ..];
        }
    }

    if (seg.len > 2 and seg[0] == '(' and seg[seg.len - 1] == ')') {
        seg = seg[1 .. seg.len - 1];
    } else if (seg.len > 2 and seg[0] == '[' and seg[seg.len - 1] == ']') {
        seg = seg[1 .. seg.len - 1];
    }
    if (seg.len > 2 and seg[0] == '`' and seg[seg.len - 1] == '`') {
        seg = seg[1 .. seg.len - 1];
    }

    if (seg.len == 0) return raw_symbol;
    return seg;
}

fn isDescriptorSep(c: u8) bool {
    return c == '/' or c == '#' or c == '.' or c == ':';
}

fn lastSpaceOutsideBackticks(s: []const u8) ?usize {
    var in_backticks = false;
    var last: ?usize = null;
    for (s, 0..) |c, i| {
        if (c == '`') {
            in_backticks = !in_backticks;
        } else if (c == ' ' and !in_backticks) {
            last = i;
        }
    }
    return last;
}

fn lastSepOutsideBackticks(s: []const u8) ?usize {
    var in_backticks = false;
    var last: ?usize = null;
    for (s, 0..) |c, i| {
        if (c == '`') {
            in_backticks = !in_backticks;
        } else if (!in_backticks and isDescriptorSep(c)) {
            last = i;
        }
    }
    return last;
}

fn findMatchingOpenParen(s: []const u8) ?usize {
    if (s.len == 0 or s[s.len - 1] != ')') return null;
    var depth: usize = 0;
    var in_backticks = false;
    var i: usize = s.len;
    while (i > 0) {
        i -= 1;
        const c = s[i];
        if (c == '`') {
            in_backticks = !in_backticks;
        } else if (!in_backticks) {
            if (c == ')') {
                depth += 1;
            } else if (c == '(') {
                depth -= 1;
                if (depth == 0) return i;
            }
        }
    }
    return null;
}

fn formatHoverMarkdownAlloc(
    aa: std.mem.Allocator,
    language: []const u8,
    sig_text: []const u8,
    doc_lines: []const []const u8,
) nav_index.NavError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    const trimmed_sig = std.mem.trimEnd(u8, sig_text, "\r\n");
    if (trimmed_sig.len > 0) {
        const fence_len = maxBacktickRun(trimmed_sig) + 1;
        const lang = std.mem.trim(u8, language, " \t\r\n");
        try appendFence(aa, &buf, fence_len);
        try buf.appendSlice(aa, lang);
        try buf.append(aa, '\n');
        try buf.appendSlice(aa, trimmed_sig);
        try buf.append(aa, '\n');
        try appendFence(aa, &buf, fence_len);
    }

    var wrote_doc = false;
    for (doc_lines) |raw_doc| {
        const trimmed_doc = std.mem.trimEnd(u8, raw_doc, "\r\n");
        if (std.mem.trim(u8, trimmed_doc, " \t").len == 0) continue;
        if (buf.items.len > 0) {
            if (!wrote_doc) {
                try buf.append(aa, '\n');
            } else {
                try buf.appendSlice(aa, "\n\n");
            }
        }
        try buf.appendSlice(aa, trimmed_doc);
        wrote_doc = true;
    }

    return buf.items;
}

fn maxBacktickRun(text: []const u8) usize {
    var max_run: usize = 2;
    var run: usize = 0;
    for (text) |c| {
        if (c == '`') {
            run += 1;
            if (run > max_run) max_run = run;
        } else {
            run = 0;
        }
    }
    return max_run;
}

fn appendFence(aa: std.mem.Allocator, buf: *std.ArrayList(u8), count: usize) nav_index.NavError!void {
    std.debug.assert(count >= 3);
    try buf.appendNTimes(aa, '`', count);
}
