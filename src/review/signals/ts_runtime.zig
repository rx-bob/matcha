const std = @import("std");

pub const max_file_bytes: usize = 1024 * 1024;

pub const TSPoint = extern struct {
    row: u32,
    column: u32,
};

pub const TSParser = opaque {};
pub const TSTree = opaque {};
pub const TSLanguage = opaque {};

pub const TSNode = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const TSTree,
};

extern "c" fn ts_parser_new() ?*TSParser;
extern "c" fn ts_parser_delete(self: ?*TSParser) void;
extern "c" fn ts_parser_set_language(self: *TSParser, language: *const TSLanguage) bool;
extern "c" fn ts_parser_parse_string(
    self: *TSParser,
    old_tree: ?*const TSTree,
    string: [*]const u8,
    length: u32,
) ?*TSTree;

extern "c" fn ts_tree_delete(self: ?*TSTree) void;
extern "c" fn ts_tree_root_node(self: *const TSTree) TSNode;

extern "c" fn ts_node_type(self: TSNode) ?[*:0]const u8;
extern "c" fn ts_node_child_count(self: TSNode) u32;
extern "c" fn ts_node_child(self: TSNode, child_index: u32) TSNode;
extern "c" fn ts_node_named_child_count(self: TSNode) u32;
extern "c" fn ts_node_named_child(self: TSNode, child_index: u32) TSNode;
extern "c" fn ts_node_child_by_field_name(
    self: TSNode,
    name: [*]const u8,
    name_length: u32,
) TSNode;
extern "c" fn ts_node_start_point(self: TSNode) TSPoint;
extern "c" fn ts_node_end_point(self: TSNode) TSPoint;
extern "c" fn ts_node_start_byte(self: TSNode) u32;
extern "c" fn ts_node_end_byte(self: TSNode) u32;
extern "c" fn ts_node_has_error(self: TSNode) bool;

extern "c" fn tree_sitter_typescript() *const TSLanguage;
extern "c" fn tree_sitter_tsx() *const TSLanguage;
extern "c" fn tree_sitter_javascript() *const TSLanguage;
extern "c" fn tree_sitter_java() *const TSLanguage;
extern "c" fn tree_sitter_ruby() *const TSLanguage;
extern "c" fn tree_sitter_zig() *const TSLanguage;
extern "c" fn tree_sitter_goose() *const TSLanguage;

pub const Language = enum {
    typescript,
    tsx,
    javascript,
    java,
    ruby,
    zig,
    goose,

    pub fn cLanguage(self: Language) *const TSLanguage {
        return switch (self) {
            .typescript => tree_sitter_typescript(),
            .tsx => tree_sitter_tsx(),
            .javascript => tree_sitter_javascript(),
            .java => tree_sitter_java(),
            .ruby => tree_sitter_ruby(),
            .zig => tree_sitter_zig(),
            .goose => tree_sitter_goose(),
        };
    }
};

pub const InitError = error{
    OutOfMemory,
    LanguageRejected,
};

pub const ParseError = error{
    FileTooLarge,
    OutOfMemory,
};

pub fn languageForPath(path: []const u8) ?Language {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
    const extension = path[dot + 1 ..];
    if (extension.len == 0) return null;
    for (path_suffixes) |entry| {
        if (std.mem.eql(u8, entry.suffix, extension)) return entry.language;
    }
    return null;
}

const path_suffixes = [_]struct { suffix: []const u8, language: Language }{
    .{ .suffix = "ts", .language = .typescript },
    .{ .suffix = "mts", .language = .typescript },
    .{ .suffix = "cts", .language = .typescript },
    .{ .suffix = "tsx", .language = .tsx },
    .{ .suffix = "js", .language = .javascript },
    .{ .suffix = "jsx", .language = .javascript },
    .{ .suffix = "mjs", .language = .javascript },
    .{ .suffix = "cjs", .language = .javascript },
    .{ .suffix = "java", .language = .java },
    .{ .suffix = "rb", .language = .ruby },
    .{ .suffix = "rake", .language = .ruby },
    .{ .suffix = "zig", .language = .zig },
    .{ .suffix = "goose", .language = .goose },
    .{ .suffix = "gs", .language = .goose },
};

pub const Parser = struct {
    handle: *TSParser,

    pub fn init(language: Language) InitError!Parser {
        const handle = ts_parser_new() orelse return error.OutOfMemory;
        errdefer ts_parser_delete(handle);
        if (!ts_parser_set_language(handle, language.cLanguage())) return error.LanguageRejected;
        return .{ .handle = handle };
    }

    pub fn deinit(self: *Parser) void {
        ts_parser_delete(self.handle);
        self.handle = undefined;
    }

    pub fn parse(self: *Parser, source: []const u8) ParseError!Tree {
        if (source.len > max_file_bytes) return error.FileTooLarge;
        const pointer: [*]const u8 = if (source.len == 0) empty_source.ptr else source.ptr;
        const handle = ts_parser_parse_string(self.handle, null, pointer, @intCast(source.len)) orelse
            return error.OutOfMemory;
        return .{ .handle = handle };
    }
};

const empty_source = "";

pub const Tree = struct {
    handle: *TSTree,

    pub fn deinit(self: *Tree) void {
        ts_tree_delete(self.handle);
        self.handle = undefined;
    }

    pub fn root(self: *const Tree) Node {
        return .{ .raw = ts_tree_root_node(self.handle) };
    }
};

pub const Node = struct {
    raw: TSNode,

    pub fn kind(self: Node) []const u8 {
        if (self.isNull()) return "";
        const name = ts_node_type(self.raw) orelse return "";
        return std.mem.span(name);
    }

    pub fn isNull(self: Node) bool {
        return self.raw.id == null;
    }

    pub fn hasError(self: Node) bool {
        if (self.isNull()) return false;
        return ts_node_has_error(self.raw);
    }

    pub fn childCount(self: Node) u32 {
        if (self.isNull()) return 0;
        return ts_node_child_count(self.raw);
    }

    pub fn child(self: Node, index: u32) Node {
        if (self.isNull()) return null_node;
        if (index >= ts_node_child_count(self.raw)) return null_node;
        return .{ .raw = ts_node_child(self.raw, index) };
    }

    pub fn namedChildCount(self: Node) u32 {
        if (self.isNull()) return 0;
        return ts_node_named_child_count(self.raw);
    }

    pub fn namedChild(self: Node, index: u32) Node {
        if (self.isNull()) return null_node;
        if (index >= ts_node_named_child_count(self.raw)) return null_node;
        return .{ .raw = ts_node_named_child(self.raw, index) };
    }

    pub fn childByFieldName(self: Node, name: []const u8) Node {
        if (self.isNull()) return null_node;
        if (name.len == 0 or name.len > std.math.maxInt(u32)) return null_node;
        return .{ .raw = ts_node_child_by_field_name(self.raw, name.ptr, @intCast(name.len)) };
    }

    pub fn startPoint(self: Node) TSPoint {
        if (self.isNull()) return zero_point;
        return ts_node_start_point(self.raw);
    }

    pub fn endPoint(self: Node) TSPoint {
        if (self.isNull()) return zero_point;
        return ts_node_end_point(self.raw);
    }

    pub fn startByte(self: Node) u32 {
        if (self.isNull()) return 0;
        return ts_node_start_byte(self.raw);
    }

    pub fn endByte(self: Node) u32 {
        if (self.isNull()) return 0;
        return ts_node_end_byte(self.raw);
    }
};

const zero_point = TSPoint{ .row = 0, .column = 0 };

pub const null_node = Node{ .raw = .{
    .context = .{ 0, 0, 0, 0 },
    .id = null,
    .tree = null,
} };

comptime {
    std.debug.assert(max_file_bytes <= std.math.maxInt(u32));
    std.debug.assert(path_suffixes.len > 0);
    std.debug.assert(@sizeOf(TSPoint) == 8);
    std.debug.assert(@sizeOf(TSNode) == 32);
}
