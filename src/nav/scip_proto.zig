const std = @import("std");
const nav_index = @import("nav_index.zig");

pub const max_input_bytes: usize = 128 * 1024 * 1024;
pub const max_nesting_depth: u8 = 32;
pub const max_records: usize = nav_index.max_records;
pub const max_varint_bytes: usize = 10;
pub const max_field_number: u32 = (1 << 29) - 1;

pub const DecodeError = error{
    InputTooLarge,
    UnexpectedEof,
    InvalidTag,
    InvalidWireType,
    VarintOverflow,
    IntegerOverflow,
    NestingTooDeep,
    InvalidRange,
    TooManyRecords,
    OutOfMemory,
};

pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    length_delimited = 2,
    start_group = 3,
    end_group = 4,
    fixed32 = 5,
    invalid_6 = 6,
    invalid_7 = 7,
};

pub const Tag = struct {
    field_number: u32,
    wire_type: WireType,
};

pub const SymbolRole = struct {
    pub const definition: i32 = 0x1;
    pub const import: i32 = 0x2;
    pub const write_access: i32 = 0x4;
    pub const read_access: i32 = 0x8;
    pub const generated: i32 = 0x10;
    pub const test_symbol: i32 = 0x20;
    pub const forward_definition: i32 = 0x40;
};

pub const Occurrence = struct {
    range: nav_index.Range,
    symbol: []const u8 = "",
    symbol_roles: i32 = 0,
    override_documentation: []const []const u8 = &.{},

    pub fn isDefinition(self: Occurrence) bool {
        return (self.symbol_roles & SymbolRole.definition) != 0;
    }
};

pub const SignatureDocumentation = struct {
    language: []const u8 = "",
    text: []const u8 = "",
};

pub const SymbolInformation = struct {
    symbol: []const u8 = "",
    documentation: []const []const u8 = &.{},
    display_name: []const u8 = "",
    signature_documentation: ?SignatureDocumentation = null,
};

pub const Document = struct {
    language: []const u8 = "",
    relative_path: []const u8 = "",
    occurrences: []const Occurrence = &.{},
    symbols: []const SymbolInformation = &.{},
    text: []const u8 = "",
};

pub const Index = struct {
    documents: []const Document = &.{},
    external_symbols: []const SymbolInformation = &.{},
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        _ = allocator;
        if (self.arena) |*arena| {
            arena.deinit();
            self.arena = null;
        }
        self.documents = &.{};
        self.external_symbols = &.{};
    }
};

pub const WireReader = struct {
    data: []const u8,
    pos: usize = 0,
    depth: u8 = 0,

    pub fn init(data: []const u8) DecodeError!WireReader {
        return initWithDepth(data, 0);
    }

    pub fn initWithDepth(data: []const u8, depth: u8) DecodeError!WireReader {
        if (data.len > max_input_bytes) return error.InputTooLarge;
        if (depth > max_nesting_depth) return error.NestingTooDeep;
        return .{
            .data = data,
            .pos = 0,
            .depth = depth,
        };
    }

    pub fn hasMore(self: WireReader) bool {
        std.debug.assert(self.pos <= self.data.len);
        return self.pos < self.data.len;
    }

    pub fn remaining(self: WireReader) []const u8 {
        std.debug.assert(self.pos <= self.data.len);
        return self.data[self.pos..];
    }

    pub fn enterSubmessage(self: *WireReader) DecodeError!WireReader {
        if (self.depth >= max_nesting_depth) return error.NestingTooDeep;
        const sub_bytes = try self.readBytes();
        return .{
            .data = sub_bytes,
            .pos = 0,
            .depth = self.depth + 1,
        };
    }

    pub fn readTag(self: *WireReader) DecodeError!Tag {
        const raw = try self.readVarint();
        if (raw == 0) return error.InvalidTag;
        const field_number_u64 = raw >> 3;
        if (field_number_u64 == 0 or field_number_u64 > max_field_number) {
            return error.InvalidTag;
        }
        const wire_type: WireType = @fromBackingInt(@intCast(@as(u3, @truncate(raw))));
        return .{
            .field_number = @intCast(field_number_u64),
            .wire_type = wire_type,
        };
    }

    pub fn readVarint(self: *WireReader) DecodeError!u64 {
        std.debug.assert(self.pos <= self.data.len);
        var result: u64 = 0;
        var shift: u6 = 0;
        var count: usize = 0;
        while (count < max_varint_bytes) : (count += 1) {
            if (self.pos >= self.data.len) return error.UnexpectedEof;
            const byte = self.data[self.pos];
            self.pos += 1;
            if (count == max_varint_bytes - 1) {
                if (byte > 0x01) return error.VarintOverflow;
                return result | (@as(u64, byte) << 63);
            }
            result |= @as(u64, byte & 0x7f) << shift;
            if ((byte & 0x80) == 0) return result;
            shift += 7;
        }
        return error.VarintOverflow;
    }

    pub fn readInt32(self: *WireReader) DecodeError!i32 {
        const raw = try self.readVarint();
        const signed: i64 = @bitCast(raw);
        if (signed < std.math.minInt(i32) or signed > std.math.maxInt(i32)) {
            return error.IntegerOverflow;
        }
        return @intCast(signed);
    }

    pub fn readSint32(self: *WireReader) DecodeError!i32 {
        const raw = try self.readVarint();
        if (raw > std.math.maxInt(u32)) return error.IntegerOverflow;
        return zigzagDecode32(@intCast(raw));
    }

    pub fn readSint64(self: *WireReader) DecodeError!i64 {
        const raw = try self.readVarint();
        return zigzagDecode64(raw);
    }

    pub fn readBytes(self: *WireReader) DecodeError![]const u8 {
        std.debug.assert(self.pos <= self.data.len);
        const len_u64 = try self.readVarint();
        const avail = self.data.len - self.pos;
        if (len_u64 > avail) return error.UnexpectedEof;
        const len: usize = @intCast(len_u64);
        const slice = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    pub fn readFixed32(self: *WireReader) DecodeError!u32 {
        std.debug.assert(self.pos <= self.data.len);
        if (self.data.len - self.pos < 4) return error.UnexpectedEof;
        const bytes = self.data[self.pos..][0..4];
        self.pos += 4;
        return std.mem.readInt(u32, bytes, .little);
    }

    pub fn readFixed64(self: *WireReader) DecodeError!u64 {
        std.debug.assert(self.pos <= self.data.len);
        if (self.data.len - self.pos < 8) return error.UnexpectedEof;
        const bytes = self.data[self.pos..][0..8];
        self.pos += 8;
        return std.mem.readInt(u64, bytes, .little);
    }

    pub fn skipField(self: *WireReader, wire_type: WireType) DecodeError!void {
        switch (wire_type) {
            .varint => _ = try self.readVarint(),
            .fixed64 => _ = try self.readFixed64(),
            .length_delimited => _ = try self.readBytes(),
            .fixed32 => _ = try self.readFixed32(),
            .start_group, .end_group, .invalid_6, .invalid_7 => return error.InvalidWireType,
        }
    }
};

pub fn zigzagDecode32(v: u32) i32 {
    const shifted: i32 = @bitCast(v >> 1);
    const mask: i32 = -%@as(i32, @intCast(v & 1));
    return shifted ^ mask;
}

pub fn zigzagDecode64(v: u64) i64 {
    const shifted: i64 = @bitCast(v >> 1);
    const mask: i64 = -%@as(i64, @intCast(v & 1));
    return shifted ^ mask;
}

const DecodeContext = struct {
    record_count: usize = 0,

    fn countRecord(self: *DecodeContext) DecodeError!void {
        if (self.record_count >= max_records) return error.TooManyRecords;
        self.record_count += 1;
    }
};

pub fn decodeIndexAlloc(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Index {
    var reader = try WireReader.init(bytes);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var ctx: DecodeContext = .{};
    var documents: std.ArrayList(Document) = .empty;
    defer documents.deinit(allocator);
    var external_symbols: std.ArrayList(SymbolInformation) = .empty;
    defer external_symbols.deinit(allocator);

    while (reader.hasMore()) {
        const tag = try reader.readTag();
        switch (tag.field_number) {
            2 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                try ctx.countRecord();
                var sub = try reader.enterSubmessage();
                const doc = try decodeDocument(allocator, aa, &sub, &ctx);
                try documents.append(allocator, doc);
            },
            3 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                try ctx.countRecord();
                var sub = try reader.enterSubmessage();
                const sym = try decodeSymbolInformation(allocator, aa, &sub, &ctx);
                try external_symbols.append(allocator, sym);
            },
            else => try reader.skipField(tag.wire_type),
        }
    }

    const docs_slice = if (documents.items.len > 0) try aa.dupe(Document, documents.items) else &.{};
    const ext_slice = if (external_symbols.items.len > 0) try aa.dupe(SymbolInformation, external_symbols.items) else &.{};

    return .{
        .documents = docs_slice,
        .external_symbols = ext_slice,
        .arena = arena,
    };
}

fn decodeDocument(
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    reader: *WireReader,
    ctx: *DecodeContext,
) DecodeError!Document {
    var doc: Document = .{};
    var occurrences: std.ArrayList(Occurrence) = .empty;
    defer occurrences.deinit(allocator);
    var symbols: std.ArrayList(SymbolInformation) = .empty;
    defer symbols.deinit(allocator);

    while (reader.hasMore()) {
        const tag = try reader.readTag();
        switch (tag.field_number) {
            1 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                doc.relative_path = try reader.readBytes();
            },
            2 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                try ctx.countRecord();
                var sub = try reader.enterSubmessage();
                const occ = try decodeOccurrence(allocator, aa, &sub, ctx);
                try occurrences.append(allocator, occ);
            },
            3 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                try ctx.countRecord();
                var sub = try reader.enterSubmessage();
                const sym = try decodeSymbolInformation(allocator, aa, &sub, ctx);
                try symbols.append(allocator, sym);
            },
            4 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                doc.language = try reader.readBytes();
            },
            5 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                doc.text = try reader.readBytes();
            },
            else => try reader.skipField(tag.wire_type),
        }
    }

    doc.occurrences = if (occurrences.items.len > 0) try aa.dupe(Occurrence, occurrences.items) else &.{};
    doc.symbols = if (symbols.items.len > 0) try aa.dupe(SymbolInformation, symbols.items) else &.{};
    return doc;
}

fn decodeOccurrence(
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    reader: *WireReader,
    ctx: *DecodeContext,
) DecodeError!Occurrence {
    var range_parts: [4]u32 = undefined;
    var range_len: usize = 0;
    var symbol: []const u8 = "";
    var symbol_roles: i32 = 0;
    var override_docs: std.ArrayList([]const u8) = .empty;
    defer override_docs.deinit(allocator);

    while (reader.hasMore()) {
        const tag = try reader.readTag();
        switch (tag.field_number) {
            1 => switch (tag.wire_type) {
                .varint => {
                    const val = try reader.readInt32();
                    try appendRangePart(&range_parts, &range_len, val);
                },
                .length_delimited => {
                    var packed_reader = try reader.enterSubmessage();
                    while (packed_reader.hasMore()) {
                        const val = try packed_reader.readInt32();
                        try appendRangePart(&range_parts, &range_len, val);
                    }
                },
                else => return error.InvalidWireType,
            },
            2 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                symbol = try reader.readBytes();
            },
            3 => {
                if (tag.wire_type != .varint) return error.InvalidWireType;
                symbol_roles = try reader.readInt32();
            },
            4 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                try ctx.countRecord();
                try override_docs.append(allocator, try reader.readBytes());
            },
            else => try reader.skipField(tag.wire_type),
        }
    }

    const range = try normalizeRange(range_parts[0..range_len]);
    const override_slice = if (override_docs.items.len > 0) try aa.dupe([]const u8, override_docs.items) else &.{};

    return .{
        .range = range,
        .symbol = symbol,
        .symbol_roles = symbol_roles,
        .override_documentation = override_slice,
    };
}

fn decodeSymbolInformation(
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    reader: *WireReader,
    ctx: *DecodeContext,
) DecodeError!SymbolInformation {
    var sym: SymbolInformation = .{};
    var docs: std.ArrayList([]const u8) = .empty;
    defer docs.deinit(allocator);

    while (reader.hasMore()) {
        const tag = try reader.readTag();
        switch (tag.field_number) {
            1 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                sym.symbol = try reader.readBytes();
            },
            3 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                try ctx.countRecord();
                try docs.append(allocator, try reader.readBytes());
            },
            7 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                sym.display_name = try reader.readBytes();
            },
            8 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                var sub = try reader.enterSubmessage();
                var sig = sym.signature_documentation orelse SignatureDocumentation{};
                try decodeSignatureDocumentation(&sub, &sig);
                sym.signature_documentation = sig;
            },
            else => try reader.skipField(tag.wire_type),
        }
    }

    sym.documentation = if (docs.items.len > 0) try aa.dupe([]const u8, docs.items) else &.{};
    return sym;
}

fn decodeSignatureDocumentation(
    reader: *WireReader,
    sig: *SignatureDocumentation,
) DecodeError!void {
    while (reader.hasMore()) {
        const tag = try reader.readTag();
        switch (tag.field_number) {
            4 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                sig.language = try reader.readBytes();
            },
            5 => {
                if (tag.wire_type != .length_delimited) return error.InvalidWireType;
                sig.text = try reader.readBytes();
            },
            else => try reader.skipField(tag.wire_type),
        }
    }
}

fn appendRangePart(parts: *[4]u32, len: *usize, value: i32) DecodeError!void {
    if (value < 0) return error.InvalidRange;
    if (len.* >= parts.len) return error.InvalidRange;
    parts[len.*] = @intCast(value);
    len.* += 1;
}

fn normalizeRange(parts: []const u32) DecodeError!nav_index.Range {
    if (parts.len == 3) {
        const line = parts[0];
        const start_col = parts[1];
        const end_col = parts[2];
        if (start_col > end_col) return error.InvalidRange;
        return .{
            .start_line = line,
            .start_col = start_col,
            .end_line = line,
            .end_col = end_col,
        };
    }
    if (parts.len == 4) {
        const start_line = parts[0];
        const start_col = parts[1];
        const end_line = parts[2];
        const end_col = parts[3];
        if (start_line > end_line or (start_line == end_line and start_col > end_col)) {
            return error.InvalidRange;
        }
        return .{
            .start_line = start_line,
            .start_col = start_col,
            .end_line = end_line,
            .end_col = end_col,
        };
    }
    return error.InvalidRange;
}
