const std = @import("std");
const nav = @import("../../src/nav/nav_index.zig");
const scip = @import("../../src/nav/scip_proto.zig");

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

    fn appendTag(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, wire_type: scip.WireType) !void {
        const tag = (@as(u64, field_number) << 3) | @backingInt(wire_type);
        try self.appendVarint(allocator, tag);
    }

    fn appendBytesField(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, bytes: []const u8) !void {
        try self.appendTag(allocator, field_number, .length_delimited);
        try self.appendVarint(allocator, bytes.len);
        try self.buf.appendSlice(allocator, bytes);
    }

    fn appendVarintField(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: u64) !void {
        try self.appendTag(allocator, field_number, .varint);
        try self.appendVarint(allocator, value);
    }

    fn appendInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: i32) !void {
        try self.appendTag(allocator, field_number, .varint);
        try self.appendInt32(allocator, value);
    }

    fn appendFixed32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: u32) !void {
        try self.appendTag(allocator, field_number, .fixed32);
        var raw: [4]u8 = undefined;
        std.mem.writeInt(u32, &raw, value, .little);
        try self.buf.appendSlice(allocator, &raw);
    }

    fn appendFixed64Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: u64) !void {
        try self.appendTag(allocator, field_number, .fixed64);
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        try self.buf.appendSlice(allocator, &raw);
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

test "WireReader decodes varint, int32, sint32, sint64, fixed32, fixed64, and skips unknown fields" {
    const allocator = std.testing.allocator;
    var pb: ProtoBuilder = .{};
    defer pb.deinit(allocator);

    try pb.appendVarintField(allocator, 1, 0);
    try pb.appendVarintField(allocator, 2, 150);
    try pb.appendInt32Field(allocator, 3, -42);
    try pb.appendVarintField(allocator, 4, 3);
    try pb.appendVarintField(allocator, 5, 0xffff_fffe);
    try pb.appendFixed32Field(allocator, 6, 0x1234_5678);
    try pb.appendFixed64Field(allocator, 7, 0x0123_4567_89ab_cdef);
    try pb.appendBytesField(allocator, 8, "hello");
    try pb.appendVarintField(allocator, 9, 999);

    var reader = try scip.WireReader.init(pb.buf.items);

    const t1 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 1), t1.field_number);
    try std.testing.expectEqual(@as(u64, 0), try reader.readVarint());

    const t2 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 2), t2.field_number);
    try std.testing.expectEqual(@as(u64, 150), try reader.readVarint());

    const t3 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 3), t3.field_number);
    try std.testing.expectEqual(@as(i32, -42), try reader.readInt32());

    const t4 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 4), t4.field_number);
    try std.testing.expectEqual(@as(i32, -2), try reader.readSint32());

    const t5 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 5), t5.field_number);
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), try reader.readSint32());

    const t6 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 6), t6.field_number);
    try reader.skipField(t6.wire_type);

    const t7 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 7), t7.field_number);
    try reader.skipField(t7.wire_type);

    const t8 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 8), t8.field_number);
    try reader.skipField(t8.wire_type);

    const t9 = try reader.readTag();
    try std.testing.expectEqual(@as(u32, 9), t9.field_number);
    try std.testing.expectEqual(@as(u64, 999), try reader.readVarint());
    try std.testing.expect(!reader.hasMore());

    try std.testing.expectEqual(@as(i32, 0), scip.zigzagDecode32(0));
    try std.testing.expectEqual(@as(i32, -1), scip.zigzagDecode32(1));
    try std.testing.expectEqual(@as(i32, 1), scip.zigzagDecode32(2));
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), scip.zigzagDecode32(0xffff_ffff));
    try std.testing.expectEqual(@as(i64, -1), scip.zigzagDecode64(1));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), scip.zigzagDecode64(std.math.maxInt(u64)));
}

test "decodeIndexAlloc decodes packed and unpacked 3-element and 4-element ranges with zero-copy strings" {
    const allocator = std.testing.allocator;

    var occ1: ProtoBuilder = .{};
    defer occ1.deinit(allocator);
    try occ1.appendPackedInt32Field(allocator, 1, &.{ 10, 4, 18 });
    try occ1.appendBytesField(allocator, 2, "scip-java maven pkg Foo#bar().");
    try occ1.appendInt32Field(allocator, 3, scip.SymbolRole.definition);
    try occ1.appendBytesField(allocator, 4, "override doc 1");
    try occ1.appendBytesField(allocator, 4, "override doc 2");
    try occ1.appendFixed32Field(allocator, 99, 42);

    var occ2: ProtoBuilder = .{};
    defer occ2.deinit(allocator);
    try occ2.appendInt32Field(allocator, 1, 12);
    try occ2.appendInt32Field(allocator, 1, 2);
    try occ2.appendInt32Field(allocator, 1, 15);
    try occ2.appendInt32Field(allocator, 1, 9);
    try occ2.appendBytesField(allocator, 2, "scip-java maven pkg Foo#baz().");
    try occ2.appendInt32Field(allocator, 3, scip.SymbolRole.read_access);
    try occ2.appendFixed64Field(allocator, 100, 123456);

    var doc: ProtoBuilder = .{};
    defer doc.deinit(allocator);
    try doc.appendBytesField(allocator, 1, "src/Foo.java");
    try doc.appendBytesField(allocator, 4, "java");
    try doc.appendBytesField(allocator, 5, "class Foo {}");
    try doc.appendBytesField(allocator, 2, occ1.buf.items);
    try doc.appendBytesField(allocator, 2, occ2.buf.items);

    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc.buf.items);

    const raw = index_pb.buf.items;
    var idx = try scip.decodeIndexAlloc(allocator, raw);
    defer idx.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), idx.documents.len);
    const decoded_doc = idx.documents[0];
    try std.testing.expectEqualStrings("src/Foo.java", decoded_doc.relative_path);
    try std.testing.expectEqualStrings("java", decoded_doc.language);
    try std.testing.expectEqualStrings("class Foo {}", decoded_doc.text);
    try std.testing.expectEqual(@as(usize, 2), decoded_doc.occurrences.len);

    const d1 = decoded_doc.occurrences[0];
    try std.testing.expectEqual(nav.Range{
        .start_line = 10,
        .start_col = 4,
        .end_line = 10,
        .end_col = 18,
    }, d1.range);
    try std.testing.expect(d1.isDefinition());
    try std.testing.expectEqualStrings("scip-java maven pkg Foo#bar().", d1.symbol);
    try std.testing.expectEqual(@as(usize, 2), d1.override_documentation.len);
    try std.testing.expectEqualStrings("override doc 1", d1.override_documentation[0]);
    try std.testing.expectEqualStrings("override doc 2", d1.override_documentation[1]);

    const d2 = decoded_doc.occurrences[1];
    try std.testing.expectEqual(nav.Range{
        .start_line = 12,
        .start_col = 2,
        .end_line = 15,
        .end_col = 9,
    }, d2.range);
    try std.testing.expect(!d2.isDefinition());
    try std.testing.expectEqual(scip.SymbolRole.read_access, d2.symbol_roles);

    const base_addr = @intFromPtr(raw.ptr);
    const end_addr = base_addr + raw.len;
    try std.testing.expect(@intFromPtr(decoded_doc.relative_path.ptr) >= base_addr);
    try std.testing.expect(@intFromPtr(decoded_doc.relative_path.ptr) + decoded_doc.relative_path.len <= end_addr);
    try std.testing.expect(@intFromPtr(d1.symbol.ptr) >= base_addr);
    try std.testing.expect(@intFromPtr(d1.symbol.ptr) + d1.symbol.len <= end_addr);
    try std.testing.expect(@intFromPtr(d1.override_documentation[0].ptr) >= base_addr);
    try std.testing.expect(@intFromPtr(d1.override_documentation[0].ptr) + d1.override_documentation[0].len <= end_addr);
}

test "decodeIndexAlloc decodes full Index with documents, symbols, signature_documentation, external_symbols, and unknown fields" {
    const allocator = std.testing.allocator;

    var sig_doc1: ProtoBuilder = .{};
    defer sig_doc1.deinit(allocator);
    try sig_doc1.appendBytesField(allocator, 4, "typescript");
    try sig_doc1.appendBytesField(allocator, 5, "function greet(name: string): string");
    try sig_doc1.appendBytesField(allocator, 2, "ignored-nested-occ");

    var sym1: ProtoBuilder = .{};
    defer sym1.deinit(allocator);
    try sym1.appendBytesField(allocator, 1, "scip-typescript npm pkg greet().");
    try sym1.appendBytesField(allocator, 3, "Greets a user.");
    try sym1.appendBytesField(allocator, 3, "Returns greeting.");
    try sym1.appendVarintField(allocator, 5, 17);
    try sym1.appendBytesField(allocator, 7, "greet");
    try sym1.appendBytesField(allocator, 8, sig_doc1.buf.items);

    var occ: ProtoBuilder = .{};
    defer occ.deinit(allocator);
    try occ.appendPackedInt32Field(allocator, 1, &.{ 0, 9, 14 });
    try occ.appendBytesField(allocator, 2, "scip-typescript npm pkg greet().");
    try occ.appendInt32Field(allocator, 3, scip.SymbolRole.definition);

    var doc1: ProtoBuilder = .{};
    defer doc1.deinit(allocator);
    try doc1.appendBytesField(allocator, 1, "src/greet.ts");
    try doc1.appendBytesField(allocator, 4, "typescript");
    try doc1.appendBytesField(allocator, 2, occ.buf.items);
    try doc1.appendBytesField(allocator, 3, sym1.buf.items);

    var doc2: ProtoBuilder = .{};
    defer doc2.deinit(allocator);
    try doc2.appendBytesField(allocator, 1, "src/main.ts");
    try doc2.appendBytesField(allocator, 4, "typescript");
    try doc2.appendBytesField(allocator, 5, "greet('world');");

    var ext_sig_a: ProtoBuilder = .{};
    defer ext_sig_a.deinit(allocator);
    try ext_sig_a.appendBytesField(allocator, 4, "typescript");

    var ext_sig_b: ProtoBuilder = .{};
    defer ext_sig_b.deinit(allocator);
    try ext_sig_b.appendBytesField(allocator, 5, "interface Promise<T>");

    var ext_sym: ProtoBuilder = .{};
    defer ext_sym.deinit(allocator);
    try ext_sym.appendBytesField(allocator, 1, "scip-typescript npm typescript lib Promise#");
    try ext_sym.appendBytesField(allocator, 3, "Represents an async value.");
    try ext_sym.appendBytesField(allocator, 7, "Promise");
    try ext_sym.appendBytesField(allocator, 8, ext_sig_a.buf.items);
    try ext_sym.appendBytesField(allocator, 8, ext_sig_b.buf.items);

    var metadata: ProtoBuilder = .{};
    defer metadata.deinit(allocator);
    try metadata.appendVarintField(allocator, 1, 1);
    try metadata.appendBytesField(allocator, 3, "file:///repo");

    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 1, metadata.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc1.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc2.buf.items);
    try index_pb.appendBytesField(allocator, 3, ext_sym.buf.items);
    try index_pb.appendVarintField(allocator, 77, 123);

    var idx = try scip.decodeIndexAlloc(allocator, index_pb.buf.items);
    defer idx.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), idx.documents.len);
    try std.testing.expectEqualStrings("src/greet.ts", idx.documents[0].relative_path);
    try std.testing.expectEqual(@as(usize, 1), idx.documents[0].symbols.len);
    try std.testing.expectEqualStrings("greet", idx.documents[0].symbols[0].display_name);
    try std.testing.expectEqual(@as(usize, 2), idx.documents[0].symbols[0].documentation.len);
    try std.testing.expectEqualStrings("Greets a user.", idx.documents[0].symbols[0].documentation[0]);
    try std.testing.expectEqualStrings("Returns greeting.", idx.documents[0].symbols[0].documentation[1]);
    try std.testing.expectEqualStrings(
        "function greet(name: string): string",
        idx.documents[0].symbols[0].signature_documentation.?.text,
    );
    try std.testing.expectEqualStrings(
        "typescript",
        idx.documents[0].symbols[0].signature_documentation.?.language,
    );

    try std.testing.expectEqualStrings("src/main.ts", idx.documents[1].relative_path);
    try std.testing.expectEqualStrings("greet('world');", idx.documents[1].text);

    try std.testing.expectEqual(@as(usize, 1), idx.external_symbols.len);
    const ext = idx.external_symbols[0];
    try std.testing.expectEqualStrings("scip-typescript npm typescript lib Promise#", ext.symbol);
    try std.testing.expectEqualStrings("Promise", ext.display_name);
    try std.testing.expectEqualStrings("Represents an async value.", ext.documentation[0]);
    try std.testing.expectEqualStrings("typescript", ext.signature_documentation.?.language);
    try std.testing.expectEqualStrings("interface Promise<T>", ext.signature_documentation.?.text);
}

test "decodeIndexAlloc decodes empty buffer into empty Index" {
    var idx = try scip.decodeIndexAlloc(std.testing.allocator, "");
    defer idx.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), idx.documents.len);
    try std.testing.expectEqual(@as(usize, 0), idx.external_symbols.len);
}

test "WireReader and decodeIndexAlloc reject malformed varints, tags, wire types, ranges, and depth" {
    const allocator = std.testing.allocator;

    const overflow_varint = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02 };
    var r1 = try scip.WireReader.init(&overflow_varint);
    try std.testing.expectError(error.VarintOverflow, r1.readVarint());

    const eleven_byte_varint = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 };
    var r2 = try scip.WireReader.init(&eleven_byte_varint);
    try std.testing.expectError(error.VarintOverflow, r2.readVarint());

    const truncated_varint = [_]u8{ 0x80, 0x80 };
    var r3 = try scip.WireReader.init(&truncated_varint);
    try std.testing.expectError(error.UnexpectedEof, r3.readVarint());

    const zero_tag = [_]u8{0x00};
    var r4 = try scip.WireReader.init(&zero_tag);
    try std.testing.expectError(error.InvalidTag, r4.readTag());

    const zero_field_num_tag = [_]u8{0x02};
    var r5 = try scip.WireReader.init(&zero_field_num_tag);
    try std.testing.expectError(error.InvalidTag, r5.readTag());

    const invalid_wire_type = [_]u8{(1 << 3) | 6};
    try std.testing.expectError(error.InvalidWireType, scip.decodeIndexAlloc(allocator, &invalid_wire_type));

    const group_wire_type = [_]u8{(1 << 3) | 3};
    try std.testing.expectError(error.InvalidWireType, scip.decodeIndexAlloc(allocator, &group_wire_type));

    const truncated_len = [_]u8{ (2 << 3) | 2, 0x05, 0x01, 0x02 };
    try std.testing.expectError(error.UnexpectedEof, scip.decodeIndexAlloc(allocator, &truncated_len));

    const truncated_fixed32 = [_]u8{ (9 << 3) | 5, 0x01, 0x02, 0x03 };
    try std.testing.expectError(error.UnexpectedEof, scip.decodeIndexAlloc(allocator, &truncated_fixed32));

    const truncated_fixed64 = [_]u8{ (9 << 3) | 1, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07 };
    try std.testing.expectError(error.UnexpectedEof, scip.decodeIndexAlloc(allocator, &truncated_fixed64));

    const wrong_doc_wire = [_]u8{ (2 << 3) | 0, 0x01 };
    try std.testing.expectError(error.InvalidWireType, scip.decodeIndexAlloc(allocator, &wrong_doc_wire));

    var bad_range_short: ProtoBuilder = .{};
    defer bad_range_short.deinit(allocator);
    try bad_range_short.appendPackedInt32Field(allocator, 1, &.{ 1, 2 });
    var doc_short: ProtoBuilder = .{};
    defer doc_short.deinit(allocator);
    try doc_short.appendBytesField(allocator, 2, bad_range_short.buf.items);
    var idx_short: ProtoBuilder = .{};
    defer idx_short.deinit(allocator);
    try idx_short.appendBytesField(allocator, 2, doc_short.buf.items);
    try std.testing.expectError(error.InvalidRange, scip.decodeIndexAlloc(allocator, idx_short.buf.items));

    var bad_range_long: ProtoBuilder = .{};
    defer bad_range_long.deinit(allocator);
    try bad_range_long.appendPackedInt32Field(allocator, 1, &.{ 1, 2, 3, 4, 5 });
    var doc_long: ProtoBuilder = .{};
    defer doc_long.deinit(allocator);
    try doc_long.appendBytesField(allocator, 2, bad_range_long.buf.items);
    var idx_long: ProtoBuilder = .{};
    defer idx_long.deinit(allocator);
    try idx_long.appendBytesField(allocator, 2, doc_long.buf.items);
    try std.testing.expectError(error.InvalidRange, scip.decodeIndexAlloc(allocator, idx_long.buf.items));

    var bad_range_neg: ProtoBuilder = .{};
    defer bad_range_neg.deinit(allocator);
    try bad_range_neg.appendPackedInt32Field(allocator, 1, &.{ -1, 0, 3 });
    var doc_neg: ProtoBuilder = .{};
    defer doc_neg.deinit(allocator);
    try doc_neg.appendBytesField(allocator, 2, bad_range_neg.buf.items);
    var idx_neg: ProtoBuilder = .{};
    defer idx_neg.deinit(allocator);
    try idx_neg.appendBytesField(allocator, 2, doc_neg.buf.items);
    try std.testing.expectError(error.InvalidRange, scip.decodeIndexAlloc(allocator, idx_neg.buf.items));

    var bad_range_inv: ProtoBuilder = .{};
    defer bad_range_inv.deinit(allocator);
    try bad_range_inv.appendPackedInt32Field(allocator, 1, &.{ 5, 10, 5, 2 });
    var doc_inv: ProtoBuilder = .{};
    defer doc_inv.deinit(allocator);
    try doc_inv.appendBytesField(allocator, 2, bad_range_inv.buf.items);
    var idx_inv: ProtoBuilder = .{};
    defer idx_inv.deinit(allocator);
    try idx_inv.appendBytesField(allocator, 2, doc_inv.buf.items);
    try std.testing.expectError(error.InvalidRange, scip.decodeIndexAlloc(allocator, idx_inv.buf.items));

    const empty_sub = [_]u8{ (1 << 3) | 2, 0x00 };
    var deep = try scip.WireReader.initWithDepth(&empty_sub, scip.max_nesting_depth);
    try std.testing.expectError(error.NestingTooDeep, deep.enterSubmessage());
    try std.testing.expectError(error.NestingTooDeep, scip.WireReader.initWithDepth(&empty_sub, scip.max_nesting_depth + 1));
}

test "decodeIndexAlloc fuzz and OOM resilience checks have zero leaks" {
    const allocator = std.testing.allocator;

    var occ: ProtoBuilder = .{};
    defer occ.deinit(allocator);
    try occ.appendPackedInt32Field(allocator, 1, &.{ 1, 2, 8 });
    try occ.appendBytesField(allocator, 2, "sym#a");
    try occ.appendInt32Field(allocator, 3, scip.SymbolRole.definition);
    try occ.appendBytesField(allocator, 4, "override");

    var sig: ProtoBuilder = .{};
    defer sig.deinit(allocator);
    try sig.appendBytesField(allocator, 5, "fn a()");

    var sym: ProtoBuilder = .{};
    defer sym.deinit(allocator);
    try sym.appendBytesField(allocator, 1, "sym#a");
    try sym.appendBytesField(allocator, 3, "doc");
    try sym.appendBytesField(allocator, 7, "a");
    try sym.appendBytesField(allocator, 8, sig.buf.items);

    var doc: ProtoBuilder = .{};
    defer doc.deinit(allocator);
    try doc.appendBytesField(allocator, 1, "a.zig");
    try doc.appendBytesField(allocator, 4, "zig");
    try doc.appendBytesField(allocator, 2, occ.buf.items);
    try doc.appendBytesField(allocator, 3, sym.buf.items);

    var index_pb: ProtoBuilder = .{};
    defer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc.buf.items);
    try index_pb.appendBytesField(allocator, 3, sym.buf.items);

    const seed = index_pb.buf.items;

    for (0..seed.len) |cut| {
        if (scip.decodeIndexAlloc(allocator, seed[0..cut])) |decoded_val| {
            var decoded = decoded_val;
            decoded.deinit(allocator);
        } else |_| {}
    }

    var prng = std.Random.DefaultPrng.init(0x5eed_cafe_1234_5678);
    const random = prng.random();
    const mutated = try allocator.alloc(u8, seed.len);
    defer allocator.free(mutated);

    for (0..256) |_| {
        @memcpy(mutated, seed);
        const mutations = 1 + random.uintLessThan(usize, 4);
        for (0..mutations) |_| {
            const idx_pos = random.uintLessThan(usize, mutated.len);
            mutated[idx_pos] = random.int(u8);
        }
        if (scip.decodeIndexAlloc(allocator, mutated)) |decoded_val| {
            var decoded = decoded_val;
            decoded.deinit(allocator);
        } else |_| {}
    }

    var rand_buf: [64]u8 = undefined;
    for (0..128) |_| {
        const len = random.uintLessThan(usize, rand_buf.len + 1);
        random.bytes(rand_buf[0..len]);
        if (scip.decodeIndexAlloc(allocator, rand_buf[0..len])) |decoded_val| {
            var decoded = decoded_val;
            decoded.deinit(allocator);
        } else |_| {}
    }

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const result = scip.decodeIndexAlloc(failing.allocator(), seed);
        if (result) |decoded_val| {
            var decoded = decoded_val;
            decoded.deinit(failing.allocator());
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(fail_index > 0);
}
