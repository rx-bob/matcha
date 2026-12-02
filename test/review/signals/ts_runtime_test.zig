const std = @import("std");
const ts_runtime = @import("../../../src/review/signals/ts_runtime.zig");

const typescript_source =
    \\function add(a: number, b: number): number {
    \\  return a + b;
    \\}
;

const tsx_source =
    \\export function Card({ title }: { title: string }) {
    \\  return <div>{title}</div>;
    \\}
;

const javascript_source =
    \\function add(a, b) {
    \\  return a + b;
    \\}
;

const java_source =
    \\class Main {
    \\  int add(int a, int b) {
    \\    return a + b;
    \\  }
    \\}
;

const ruby_source =
    \\def add(a, b)
    \\  a + b
    \\end
;

const zig_source =
    \\pub fn add(a: u32, b: u32) u32 {
    \\    return a + b;
    \\}
;

const goose_source =
    \\fn add(a: i32, b: i32) -> i32 {
    \\    return a + b;
    \\}
;

test "ts runtime parses typescript function snippets" {
    try expectFunctionRoot(.typescript, typescript_source, "program", "function_declaration");
}

test "ts runtime parses tsx function snippets" {
    try expectFunctionRoot(.tsx, tsx_source, "program", "function_declaration");
}

test "ts runtime parses javascript function snippets" {
    try expectFunctionRoot(.javascript, javascript_source, "program", "function_declaration");
}

test "ts runtime parses java method snippets" {
    try expectFunctionRoot(.java, java_source, "program", "method_declaration");
}

test "ts runtime parses ruby method snippets" {
    try expectFunctionRoot(.ruby, ruby_source, "program", "method");
}

test "ts runtime parses zig function snippets" {
    try expectFunctionRoot(.zig, zig_source, "source_file", "function_declaration");
}

test "ts runtime parses goose function snippets" {
    try expectFunctionRoot(.goose, goose_source, "source_file", "function_declaration");
}

test "ts runtime maps supported file extensions" {
    try expectLanguage(.typescript, "src/app.ts");
    try expectLanguage(.typescript, "src/app.mts");
    try expectLanguage(.typescript, "src/app.cts");
    try expectLanguage(.tsx, "src/app.tsx");
    try expectLanguage(.javascript, "src/app.js");
    try expectLanguage(.javascript, "src/app.jsx");
    try expectLanguage(.javascript, "src/app.mjs");
    try expectLanguage(.javascript, "src/app.cjs");
    try expectLanguage(.java, "src/App.java");
    try expectLanguage(.ruby, "src/app.rb");
    try expectLanguage(.ruby, "tasks/db.rake");
    try expectLanguage(.zig, "src/app.zig");
    try expectLanguage(.goose, "src/app.goose");
    try expectLanguage(.goose, "src/app.gs");
}

test "ts runtime returns null for unsupported extensions" {
    try std.testing.expect(ts_runtime.languageForPath("src/app.rs") == null);
    try std.testing.expect(ts_runtime.languageForPath("src/app.py") == null);
    try std.testing.expect(ts_runtime.languageForPath("README.md") == null);
    try std.testing.expect(ts_runtime.languageForPath("Makefile") == null);
    try std.testing.expect(ts_runtime.languageForPath("src/app.") == null);
    try std.testing.expect(ts_runtime.languageForPath("") == null);
}

test "ts runtime rejects buffers over one megabyte" {
    const allocator = std.testing.allocator;
    const source = try allocator.alloc(u8, ts_runtime.max_file_bytes + 1);
    defer allocator.free(source);
    @memset(source, ' ');
    var parser = try ts_runtime.Parser.init(.javascript);
    defer parser.deinit();
    try std.testing.expectError(error.FileTooLarge, parser.parse(source));
}

test "ts runtime accepts every vendored language" {
    const languages = [_]ts_runtime.Language{
        .typescript,
        .tsx,
        .javascript,
        .java,
        .ruby,
        .zig,
        .goose,
    };
    for (languages) |language| {
        var parser = try ts_runtime.Parser.init(language);
        defer parser.deinit();
    }
}

test "ts runtime null node accessors are total" {
    try expectNullNodeAccessors(ts_runtime.null_node);
}

test "ts runtime missing field accessors are total" {
    var parser = try ts_runtime.Parser.init(.typescript);
    defer parser.deinit();
    var tree = try parser.parse(typescript_source);
    defer tree.deinit();
    const root = tree.root();
    const missing = root.childByFieldName("does_not_exist");
    try std.testing.expect(missing.isNull());
    try expectNullNodeAccessors(missing);
}

test "ts runtime out of range child accessors are total" {
    var parser = try ts_runtime.Parser.init(.typescript);
    defer parser.deinit();
    var tree = try parser.parse(typescript_source);
    defer tree.deinit();
    const root = tree.root();
    const beyond_child = root.child(root.childCount());
    try std.testing.expect(beyond_child.isNull());
    try expectNullNodeAccessors(beyond_child);
    const beyond_named = root.namedChild(root.namedChildCount());
    try std.testing.expect(beyond_named.isNull());
    try expectNullNodeAccessors(beyond_named);
    try expectNullNodeAccessors(root.child(1024));
    try expectNullNodeAccessors(root.namedChild(1024));
    const nested = root.namedChild(0).childByFieldName("missing_field");
    try std.testing.expect(nested.isNull());
    try expectNullNodeAccessors(nested);
    try expectNullNodeAccessors(ts_runtime.null_node.child(0));
    try expectNullNodeAccessors(ts_runtime.null_node.namedChild(0));
    try expectNullNodeAccessors(ts_runtime.null_node.childByFieldName("body"));
    try expectNullNodeAccessors(ts_runtime.null_node.childByFieldName(""));
}

test "ts runtime parses malformed input without leaking" {
    var parser = try ts_runtime.Parser.init(.typescript);
    defer parser.deinit();
    var tree = try parser.parse("function ((( { const = ;");
    defer tree.deinit();
    const root = tree.root();
    try std.testing.expect(!root.isNull());
    try std.testing.expect(root.hasError());
}

test "ts runtime parses empty input" {
    var parser = try ts_runtime.Parser.init(.zig);
    defer parser.deinit();
    var tree = try parser.parse("");
    defer tree.deinit();
    const root = tree.root();
    try std.testing.expect(!root.isNull());
    try std.testing.expectEqualStrings("source_file", root.kind());
}

fn expectFunctionRoot(
    language: ts_runtime.Language,
    source: []const u8,
    root_type: []const u8,
    function_type: []const u8,
) !void {
    var parser = try ts_runtime.Parser.init(language);
    defer parser.deinit();
    var tree = try parser.parse(source);
    defer tree.deinit();
    const root = tree.root();
    try std.testing.expect(!root.isNull());
    try std.testing.expectEqualStrings(root_type, root.kind());
    try std.testing.expect(!root.hasError());
    try std.testing.expect(root.namedChildCount() > 0);
    const function_node = findType(root, function_type, 16) orelse return error.MissingFunctionNode;
    try std.testing.expect(!function_node.isNull());
    try std.testing.expect(!function_node.hasError());
    try std.testing.expect(function_node.endByte() > function_node.startByte());
    try std.testing.expect(function_node.endPoint().row >= function_node.startPoint().row);
}

test "ts runtime resolves named child fields" {
    var parser = try ts_runtime.Parser.init(.typescript);
    defer parser.deinit();
    var tree = try parser.parse(typescript_source);
    defer tree.deinit();
    const root = tree.root();
    const function_node = findType(root, "function_declaration", 16) orelse return error.MissingFunctionNode;
    const name = function_node.childByFieldName("name");
    try std.testing.expectEqualStrings("identifier", name.kind());
    try std.testing.expectEqual(@as(u32, 9), name.startByte());
    try std.testing.expectEqual(@as(u32, 12), name.endByte());
    const body = function_node.childByFieldName("body");
    try std.testing.expectEqualStrings("statement_block", body.kind());
    try std.testing.expectEqual(@as(u32, 0), body.startPoint().row);
    try std.testing.expectEqual(@as(u32, 2), body.endPoint().row);
    try std.testing.expect((function_node.child(function_node.childCount())).isNull());
}

fn findType(node: ts_runtime.Node, wanted: []const u8, depth: u8) ?ts_runtime.Node {
    if (depth == 0) return null;
    if (std.mem.eql(u8, node.kind(), wanted)) return node;
    const count = node.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.namedChild(index);
        if (findType(child, wanted, depth - 1)) |found| return found;
    }
    return null;
}

fn expectNullNodeAccessors(node: ts_runtime.Node) !void {
    try std.testing.expect(node.isNull());
    try std.testing.expectEqualStrings("", node.kind());
    try std.testing.expect(!node.hasError());
    try std.testing.expectEqual(@as(u32, 0), node.childCount());
    try std.testing.expectEqual(@as(u32, 0), node.namedChildCount());
    try std.testing.expect(node.child(0).isNull());
    try std.testing.expect(node.namedChild(0).isNull());
    try std.testing.expect(node.childByFieldName("body").isNull());
    try std.testing.expectEqual(@as(u32, 0), node.startPoint().row);
    try std.testing.expectEqual(@as(u32, 0), node.startPoint().column);
    try std.testing.expectEqual(@as(u32, 0), node.endPoint().row);
    try std.testing.expectEqual(@as(u32, 0), node.endPoint().column);
    try std.testing.expectEqual(@as(u32, 0), node.startByte());
    try std.testing.expectEqual(@as(u32, 0), node.endByte());
}

fn expectLanguage(language: ts_runtime.Language, path: []const u8) !void {
    const actual = ts_runtime.languageForPath(path) orelse return error.MissingLanguage;
    try std.testing.expectEqual(language, actual);
}
