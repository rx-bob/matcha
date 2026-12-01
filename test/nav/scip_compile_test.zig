const std = @import("std");
const nav = @import("../../src/nav/nav_index.zig");
const scip_proto = @import("../../src/nav/scip_proto.zig");
const scip_compile = @import("../../src/nav/scip_compile.zig");

const ProtoBuilder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *ProtoBuilder, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }

    fn appendVarint(self: *ProtoBuilder, allocator: std.mem.Allocator, value: u64) !void {
        var v = value;
        while (v >= 0x80) {
            try self.buf.append(allocator, @as(u8, @truncate(v)) | 0x80);
            v >>= 7;
        }
        try self.buf.append(allocator, @truncate(v));
    }

    fn appendInt32(self: *ProtoBuilder, allocator: std.mem.Allocator, value: i32) !void {
        const extended: i64 = value;
        try self.appendVarint(allocator, @bitCast(extended));
    }

    fn appendTag(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, wire_type: scip_proto.WireType) !void {
        const tag = (@as(u64, field_number) << 3) | @backingInt(wire_type);
        try self.appendVarint(allocator, tag);
    }

    fn appendBytesField(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, bytes: []const u8) !void {
        try self.appendTag(allocator, field_number, .length_delimited);
        try self.appendVarint(allocator, bytes.len);
        try self.buf.appendSlice(allocator, bytes);
    }

    fn appendInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: i32) !void {
        try self.appendTag(allocator, field_number, .varint);
        try self.appendInt32(allocator, value);
    }

    fn appendPackedInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, values: []const i32) !void {
        var inner: ProtoBuilder = .{};
        defer inner.deinit(allocator);
        for (values) |v| {
            try inner.appendInt32(allocator, v);
        }
        try self.appendBytesField(allocator, field_number, inner.buf.items);
    }
};

fn buildSignatureDoc(
    allocator: std.mem.Allocator,
    language: []const u8,
    text: []const u8,
) ![]u8 {
    var pb: ProtoBuilder = .{};
    errdefer pb.deinit(allocator);
    if (language.len > 0) try pb.appendBytesField(allocator, 4, language);
    if (text.len > 0) try pb.appendBytesField(allocator, 5, text);
    return pb.buf.toOwnedSlice(allocator);
}

fn buildSymbolInfo(
    allocator: std.mem.Allocator,
    symbol: []const u8,
    display_name: []const u8,
    docs: []const []const u8,
    sig_language: []const u8,
    sig_text: []const u8,
) ![]u8 {
    var pb: ProtoBuilder = .{};
    errdefer pb.deinit(allocator);
    try pb.appendBytesField(allocator, 1, symbol);
    for (docs) |d| {
        try pb.appendBytesField(allocator, 3, d);
    }
    if (display_name.len > 0) try pb.appendBytesField(allocator, 7, display_name);
    if (sig_language.len > 0 or sig_text.len > 0) {
        const sig_bytes = try buildSignatureDoc(allocator, sig_language, sig_text);
        defer allocator.free(sig_bytes);
        try pb.appendBytesField(allocator, 8, sig_bytes);
    }
    return pb.buf.toOwnedSlice(allocator);
}

fn buildOccurrence(
    allocator: std.mem.Allocator,
    range: []const i32,
    symbol: []const u8,
    roles: i32,
    override_docs: []const []const u8,
) ![]u8 {
    var pb: ProtoBuilder = .{};
    errdefer pb.deinit(allocator);
    try pb.appendPackedInt32Field(allocator, 1, range);
    if (symbol.len > 0) try pb.appendBytesField(allocator, 2, symbol);
    if (roles != 0) try pb.appendInt32Field(allocator, 3, roles);
    for (override_docs) |d| {
        try pb.appendBytesField(allocator, 4, d);
    }
    return pb.buf.toOwnedSlice(allocator);
}

test "compileScipAlloc resolves cross-file definition, references, and hover" {
    const allocator = std.testing.allocator;

    const greet_sym = "scip-java maven com.example app 1.0.0 com/example/Greeter#greet().";
    const list_sym = "scip-java maven java jdk 17 java/util/List#";

    const occ_def = try buildOccurrence(allocator, &.{ 4, 14, 19 }, greet_sym, scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ_def);
    const occ_ref_same = try buildOccurrence(allocator, &.{ 9, 8, 13 }, greet_sym, scip_proto.SymbolRole.read_access, &.{});
    defer allocator.free(occ_ref_same);
    const info_greet = try buildSymbolInfo(
        allocator,
        greet_sym,
        "greet",
        &.{ "Sends a greeting.", "Returns nothing." },
        "",
        "public void greet()",
    );
    defer allocator.free(info_greet);

    var doc1: ProtoBuilder = .{};
    defer doc1.deinit(allocator);
    try doc1.appendBytesField(allocator, 1, "src/Greeter.java");
    try doc1.appendBytesField(allocator, 4, "java");
    try doc1.appendBytesField(allocator, 2, occ_def);
    try doc1.appendBytesField(allocator, 2, occ_ref_same);
    try doc1.appendBytesField(allocator, 3, info_greet);

    const occ_ref_other = try buildOccurrence(allocator, &.{ 12, 4, 9 }, greet_sym, 0, &.{});
    defer allocator.free(occ_ref_other);
    const occ_ext = try buildOccurrence(allocator, &.{ 2, 8, 12 }, list_sym, 0, &.{});
    defer allocator.free(occ_ext);

    var doc2: ProtoBuilder = .{};
    defer doc2.deinit(allocator);
    try doc2.appendBytesField(allocator, 1, "src/Main.java");
    try doc2.appendBytesField(allocator, 4, "java");
    try doc2.appendBytesField(allocator, 2, occ_ref_other);
    try doc2.appendBytesField(allocator, 2, occ_ext);

    const ext_list = try buildSymbolInfo(
        allocator,
        list_sym,
        "",
        &.{"An ordered collection."},
        "java",
        "public interface List<E>",
    );
    defer allocator.free(ext_list);

    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc1.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc2.buf.items);
    try index_pb.appendBytesField(allocator, 3, ext_list);

    var snap = try scip_compile.compileScipAlloc(allocator, index_pb.buf.items);
    defer snap.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), snap.files.len);
    try std.testing.expectEqual(@as(usize, 2), snap.symbols.len);

    const def_res = try snap.definition(allocator, "src/Main.java", 13, 5);
    defer def_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), def_res.locations.len);
    try std.testing.expectEqualStrings("src/Greeter.java", def_res.locations[0].path);
    try std.testing.expectEqual(@as(u32, 5), def_res.locations[0].start_line);
    try std.testing.expectEqual(@as(u32, 15), def_res.locations[0].start_col);
    try std.testing.expectEqual(@as(u32, 5), def_res.locations[0].end_line);
    try std.testing.expectEqual(@as(u32, 20), def_res.locations[0].end_col);
    try std.testing.expect(!def_res.locations[0].external);

    const refs_res = try snap.references(allocator, "src/Main.java", 13, 5);
    defer refs_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), refs_res.locations.len);
    try std.testing.expectEqualStrings("src/Greeter.java", refs_res.locations[0].path);
    try std.testing.expectEqual(@as(u32, 5), refs_res.locations[0].start_line);
    try std.testing.expectEqualStrings("src/Greeter.java", refs_res.locations[1].path);
    try std.testing.expectEqual(@as(u32, 10), refs_res.locations[1].start_line);
    try std.testing.expectEqualStrings("src/Main.java", refs_res.locations[2].path);
    try std.testing.expectEqual(@as(u32, 13), refs_res.locations[2].start_line);

    const hov_internal = try snap.hover(allocator, "src/Main.java", 13, 5);
    defer hov_internal.deinit(allocator);
    try std.testing.expect(hov_internal.found);
    try std.testing.expect(!hov_internal.external);
    try std.testing.expectEqualStrings("greet", hov_internal.symbol_name);
    try std.testing.expectEqualStrings(
        "```java\npublic void greet()\n```\nSends a greeting.\n\nReturns nothing.",
        hov_internal.markdown,
    );

    const ext_def = try snap.definition(allocator, "src/Main.java", 3, 9);
    defer ext_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), ext_def.locations.len);

    const ext_hov = try snap.hover(allocator, "src/Main.java", 3, 9);
    defer ext_hov.deinit(allocator);
    try std.testing.expect(ext_hov.found);
    try std.testing.expect(ext_hov.external);
    try std.testing.expectEqualStrings("List", ext_hov.symbol_name);
    try std.testing.expectEqualStrings(
        "```java\npublic interface List<E>\n```\nAn ordered collection.",
        ext_hov.markdown,
    );
}

test "compileScipAlloc formats hover markdown with fallback language, backticks, override_documentation, and concise descriptor names" {
    const allocator = std.testing.allocator;

    const sym_backtick = "scip-typescript npm pkg 1.0.0 src/`a.b`/Builder#`my method`().";
    const sym_override = "scip-typescript npm pkg 1.0.0 src/main.ts/render(+1).";
    const sym_param = "scip-typescript npm pkg 1.0.0 src/main.ts/render(+1).(opts)";
    const sym_ext_doc_lang = "scip-typescript npm std 1.0.0 Promise#";

    const occ1 = try buildOccurrence(allocator, &.{ 1, 0, 5 }, sym_backtick, scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ1);
    const info1 = try buildSymbolInfo(allocator, sym_backtick, "", &.{}, "", "const x = ```raw```");
    defer allocator.free(info1);

    const occ2 = try buildOccurrence(allocator, &.{ 3, 0, 6 }, sym_override, scip_proto.SymbolRole.definition, &.{"Override summary."});
    defer allocator.free(occ2);
    const info2 = try buildSymbolInfo(allocator, sym_override, "", &.{}, "ts", "function render(opts: Opts): void");
    defer allocator.free(info2);

    const occ3 = try buildOccurrence(allocator, &.{ 3, 7, 11 }, sym_param, scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ3);

    const occ4 = try buildOccurrence(allocator, &.{ 5, 0, 7 }, sym_ext_doc_lang, 0, &.{});
    defer allocator.free(occ4);

    var doc: ProtoBuilder = .{};
    defer doc.deinit(allocator);
    try doc.appendBytesField(allocator, 1, "src/main.ts");
    try doc.appendBytesField(allocator, 4, "typescript");
    try doc.appendBytesField(allocator, 2, occ1);
    try doc.appendBytesField(allocator, 2, occ2);
    try doc.appendBytesField(allocator, 2, occ3);
    try doc.appendBytesField(allocator, 2, occ4);
    try doc.appendBytesField(allocator, 3, info1);
    try doc.appendBytesField(allocator, 3, info2);

    const ext_info = try buildSymbolInfo(allocator, sym_ext_doc_lang, "Promise", &.{}, "", "interface Promise<T>");
    defer allocator.free(ext_info);
    const merge_ext_doc = try buildSymbolInfo(allocator, sym_override, "", &.{"Merged external doc."}, "", "");
    defer allocator.free(merge_ext_doc);

    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc.buf.items);
    try index_pb.appendBytesField(allocator, 3, ext_info);
    try index_pb.appendBytesField(allocator, 3, merge_ext_doc);

    var snap = try scip_compile.compileScipAlloc(allocator, index_pb.buf.items);
    defer snap.deinit(allocator);

    const h1 = try snap.hover(allocator, "src/main.ts", 2, 1);
    defer h1.deinit(allocator);
    try std.testing.expectEqualStrings("my method", h1.symbol_name);
    try std.testing.expectEqualStrings(
        "````typescript\nconst x = ```raw```\n````",
        h1.markdown,
    );

    const h2 = try snap.hover(allocator, "src/main.ts", 4, 1);
    defer h2.deinit(allocator);
    try std.testing.expectEqualStrings("render", h2.symbol_name);
    try std.testing.expectEqualStrings(
        "```ts\nfunction render(opts: Opts): void\n```\nMerged external doc.",
        h2.markdown,
    );

    const h3 = try snap.hover(allocator, "src/main.ts", 4, 8);
    defer h3.deinit(allocator);
    try std.testing.expectEqualStrings("opts", h3.symbol_name);
    try std.testing.expectEqualStrings("", h3.markdown);

    const h4 = try snap.hover(allocator, "src/main.ts", 6, 1);
    defer h4.deinit(allocator);
    try std.testing.expect(h4.external);
    try std.testing.expectEqualStrings("Promise", h4.symbol_name);
    try std.testing.expectEqualStrings(
        "```typescript\ninterface Promise<T>\n```",
        h4.markdown,
    );

    var override_pb: ProtoBuilder = .{};
    defer override_pb.deinit(allocator);
    const occ_ov = try buildOccurrence(allocator, &.{ 0, 0, 3 }, "sym#ov", scip_proto.SymbolRole.definition, &.{"From override"});
    defer allocator.free(occ_ov);
    var doc_ov: ProtoBuilder = .{};
    defer doc_ov.deinit(allocator);
    try doc_ov.appendBytesField(allocator, 1, "ov.ts");
    try doc_ov.appendBytesField(allocator, 2, occ_ov);
    try override_pb.appendBytesField(allocator, 2, doc_ov.buf.items);

    var ov_snap = try scip_compile.compileScipAlloc(allocator, override_pb.buf.items);
    defer ov_snap.deinit(allocator);
    const h_ov = try ov_snap.hover(allocator, "ov.ts", 1, 1);
    defer h_ov.deinit(allocator);
    try std.testing.expectEqualStrings("From override", h_ov.markdown);
}

test "compileScipAlloc normalizes paths, handles empty/local symbols, and sorts/deduplicates occurrences" {
    const allocator = std.testing.allocator;

    const foo_sym = "pkg/Foo#bar().";
    const other_sym = "pkg/Other#baz().";

    const occ_empty = try buildOccurrence(allocator, &.{ 0, 0, 3 }, "", 0, &.{});
    defer allocator.free(occ_empty);
    const occ_unsorted_ref = try buildOccurrence(allocator, &.{ 10, 2, 5 }, foo_sym, 0, &.{});
    defer allocator.free(occ_unsorted_ref);
    const occ_dup_ref = try buildOccurrence(allocator, &.{ 2, 4, 7 }, foo_sym, 0, &.{});
    defer allocator.free(occ_dup_ref);
    const occ_dup_def = try buildOccurrence(allocator, &.{ 2, 4, 7 }, foo_sym, scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ_dup_def);
    const occ_fwd_def = try buildOccurrence(
        allocator,
        &.{ 1, 0, 3 },
        other_sym,
        scip_proto.SymbolRole.definition | scip_proto.SymbolRole.forward_definition,
        &.{},
    );
    defer allocator.free(occ_fwd_def);
    const occ_real_def = try buildOccurrence(
        allocator,
        &.{ 5, 0, 3 },
        other_sym,
        scip_proto.SymbolRole.definition,
        &.{},
    );
    defer allocator.free(occ_real_def);
    const occ_same_span_other = try buildOccurrence(allocator, &.{ 10, 2, 5 }, other_sym, 0, &.{});
    defer allocator.free(occ_same_span_other);
    const occ_local_a = try buildOccurrence(allocator, &.{ 6, 4, 8 }, "local 0", scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ_local_a);
    const occ_local_a_ref = try buildOccurrence(allocator, &.{ 7, 4, 8 }, "local 0", 0, &.{});
    defer allocator.free(occ_local_a_ref);

    const info_local_a = try buildSymbolInfo(allocator, "local 0", "localA", &.{"First file local."}, "zig", "const localA: u32");
    defer allocator.free(info_local_a);

    var doc_a1: ProtoBuilder = .{};
    defer doc_a1.deinit(allocator);
    try doc_a1.appendBytesField(allocator, 1, ".\\src\\sub\\..\\a.zig");
    try doc_a1.appendBytesField(allocator, 4, "zig");
    try doc_a1.appendBytesField(allocator, 2, occ_empty);
    try doc_a1.appendBytesField(allocator, 2, occ_unsorted_ref);
    try doc_a1.appendBytesField(allocator, 2, occ_dup_ref);
    try doc_a1.appendBytesField(allocator, 2, occ_fwd_def);
    try doc_a1.appendBytesField(allocator, 2, occ_same_span_other);
    try doc_a1.appendBytesField(allocator, 2, occ_local_a);
    try doc_a1.appendBytesField(allocator, 2, occ_local_a_ref);
    try doc_a1.appendBytesField(allocator, 3, info_local_a);

    var doc_a2: ProtoBuilder = .{};
    defer doc_a2.deinit(allocator);
    try doc_a2.appendBytesField(allocator, 1, "././src//a.zig");
    try doc_a2.appendBytesField(allocator, 2, occ_dup_def);
    try doc_a2.appendBytesField(allocator, 2, occ_real_def);

    const occ_local_b = try buildOccurrence(allocator, &.{ 0, 0, 5 }, "local 0", scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ_local_b);
    const info_local_b = try buildSymbolInfo(allocator, "local 0", "localB", &.{"Second file local."}, "zig", "");
    defer allocator.free(info_local_b);

    var doc_b: ProtoBuilder = .{};
    defer doc_b.deinit(allocator);
    try doc_b.appendBytesField(allocator, 1, "./src/b.zig");
    try doc_b.appendBytesField(allocator, 4, "zig");
    try doc_b.appendBytesField(allocator, 2, occ_local_b);
    try doc_b.appendBytesField(allocator, 3, info_local_b);

    var doc_empty_path: ProtoBuilder = .{};
    defer doc_empty_path.deinit(allocator);
    try doc_empty_path.appendBytesField(allocator, 1, "./");

    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc_empty_path.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc_a1.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc_a2.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc_b.buf.items);

    var snap = try scip_compile.compileScipAlloc(allocator, index_pb.buf.items);
    defer snap.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), snap.files.len);
    try std.testing.expectEqualStrings("src/a.zig", snap.files[0].path);
    try std.testing.expectEqualStrings("src/b.zig", snap.files[1].path);

    const foo_refs = try snap.references(allocator, "src/a.zig", 3, 5);
    defer foo_refs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), foo_refs.locations.len);
    try std.testing.expectEqual(@as(u32, 3), foo_refs.locations[0].start_line);
    try std.testing.expectEqual(@as(u32, 11), foo_refs.locations[1].start_line);

    const foo_def = try snap.definition(allocator, "src/a.zig", 11, 3);
    defer foo_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), foo_def.locations.len);
    try std.testing.expectEqual(@as(u32, 3), foo_def.locations[0].start_line);

    const other_def = try snap.definition(allocator, "src/a.zig", 2, 1);
    defer other_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), other_def.locations.len);
    try std.testing.expectEqual(@as(u32, 6), other_def.locations[0].start_line);

    const local_a_refs = try snap.references(allocator, "src/a.zig", 8, 5);
    defer local_a_refs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), local_a_refs.locations.len);

    const local_b_refs = try snap.references(allocator, "src/b.zig", 1, 1);
    defer local_b_refs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), local_b_refs.locations.len);

    const hov_a = try snap.hover(allocator, "src/a.zig", 7, 5);
    defer hov_a.deinit(allocator);
    try std.testing.expectEqualStrings("localA", hov_a.symbol_name);
    try std.testing.expectEqualStrings("```zig\nconst localA: u32\n```\nFirst file local.", hov_a.markdown);

    const hov_b = try snap.hover(allocator, "src/b.zig", 1, 1);
    defer hov_b.deinit(allocator);
    try std.testing.expectEqualStrings("localB", hov_b.symbol_name);
    try std.testing.expectEqualStrings("Second file local.", hov_b.markdown);
}

test "compileScipAlloc handles empty input, malformed wire errors, and OOM without leaks" {
    const allocator = std.testing.allocator;

    var empty_snap = try scip_compile.compileScipAlloc(allocator, "");
    defer empty_snap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_snap.files.len);
    try std.testing.expectEqual(@as(usize, 0), empty_snap.symbols.len);

    const bad_wire = [_]u8{ (2 << 3) | 2, 0x05, 0x01 };
    try std.testing.expectError(error.UnexpectedEof, scip_compile.compileScipAlloc(allocator, &bad_wire));

    const occ1 = try buildOccurrence(allocator, &.{ 1, 2, 8 }, "sym#a", scip_proto.SymbolRole.definition, &.{});
    defer allocator.free(occ1);
    const info1 = try buildSymbolInfo(allocator, "sym#a", "a", &.{"doc"}, "zig", "fn a()");
    defer allocator.free(info1);
    var doc: ProtoBuilder = .{};
    defer doc.deinit(allocator);
    try doc.appendBytesField(allocator, 1, "./a.zig");
    try doc.appendBytesField(allocator, 4, "zig");
    try doc.appendBytesField(allocator, 2, occ1);
    try doc.appendBytesField(allocator, 3, info1);
    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc.buf.items);

    var saw_success = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (scip_compile.compileScipAlloc(failing.allocator(), index_pb.buf.items)) |built| {
            var snap = built;
            snap.deinit(failing.allocator());
            saw_success = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_success and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_success);
}
