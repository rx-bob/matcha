const std = @import("std");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const diff_heuristics = @import("diff_heuristics.zig");
const scorer = @import("scorer.zig");
const ts_runtime = @import("ts_runtime.zig");

pub const max_file_bytes: usize = ts_runtime.max_file_bytes;
pub const max_functions: usize = 8192;
pub const max_ast_nodes: usize = 1 << 20;
pub const max_ast_depth: u32 = 512;
pub const max_traversal_stack: usize = 8192;
pub const max_measure_stack: usize = 4096;
pub const max_changed_files: usize = 4096;
pub const max_changed_lines: usize = 65536;
pub const max_batch_files: usize = 2048;
pub const max_batch_bytes: usize = 32 * 1024 * 1024;
pub const max_batch_stdin_bytes: usize = 1024 * 1024;
pub const max_match_pairs: usize = 65536;
pub const max_distance_pairs: usize = 4096;
pub const max_distance_bytes: usize = 1024;
pub const anonymous_function_name = "<anonymous>";

pub const FunctionRecord = struct {
    name: []const u8,
    signature: []const u8,
    startLine: u32,
    endLine: u32,
    cyclomatic: u32,
    maxNesting: u32,
    lineCount: u32,
    paramCount: u32,
    isPublic: bool,
    signatureHash: u64,
    emptyCatchCount: u32,
    firstEmptyCatchLine: u32 = 0,
};

pub const Metrics = struct {
    cyclomatic: u32 = 1,
    maxNesting: u32 = 0,
    emptyCatchCount: u32 = 0,
    firstEmptyCatchLine: u32 = 0,
};

const Visibility = enum { export_or_public, java_modifiers, ruby_default, zig_pub, goose_export };

const LanguageSpec = struct {
    functions: []const []const u8,
    branches: []const []const u8,
    nesting: []const []const u8,
    catches: []const []const u8,
    binary_nodes: []const []const u8,
    boolean_operators: []const []const u8,
    containers: []const []const u8,
    bindings: []const []const u8,
    parameter_containers: []const []const u8,
    body_nodes: []const []const u8,
    visibility: Visibility,
};

const script_functions = [_][]const u8{
    "function_declaration",
    "generator_function_declaration",
    "function_signature",
    "method_definition",
    "arrow_function",
    "function_expression",
};

const script_branches = [_][]const u8{
    "if_statement",
    "for_statement",
    "for_in_statement",
    "while_statement",
    "do_statement",
    "switch_case",
    "catch_clause",
    "ternary_expression",
};

const script_nesting = [_][]const u8{
    "if_statement",
    "for_statement",
    "for_in_statement",
    "while_statement",
    "do_statement",
    "switch_statement",
    "try_statement",
};

const script_operators = [_][]const u8{ "&&", "||", "??" };

const script_containers = [_][]const u8{
    "class_declaration",
    "class",
    "interface_declaration",
    "enum_declaration",
    "internal_module",
};

const script_bindings = [_][]const u8{
    "variable_declarator",
    "pair",
    "field_definition",
    "public_field_definition",
    "assignment_expression",
};

const script_parameter_containers = [_][]const u8{"formal_parameters"};

const script_body_nodes = [_][]const u8{"statement_block"};

const typescript_spec: LanguageSpec = .{
    .functions = &script_functions,
    .branches = &script_branches,
    .nesting = &script_nesting,
    .catches = &.{"catch_clause"},
    .binary_nodes = &.{"binary_expression"},
    .boolean_operators = &script_operators,
    .containers = &script_containers,
    .bindings = &script_bindings,
    .parameter_containers = &script_parameter_containers,
    .body_nodes = &script_body_nodes,
    .visibility = .export_or_public,
};

const tsx_spec: LanguageSpec = typescript_spec;

const javascript_spec: LanguageSpec = typescript_spec;

const java_branches = [_][]const u8{
    "if_statement",
    "for_statement",
    "enhanced_for_statement",
    "while_statement",
    "do_statement",
    "switch_label",
    "switch_rule",
    "catch_clause",
    "ternary_expression",
};

const java_nesting = [_][]const u8{
    "if_statement",
    "for_statement",
    "enhanced_for_statement",
    "while_statement",
    "do_statement",
    "switch_expression",
    "try_statement",
};

const java_containers = [_][]const u8{
    "class_declaration",
    "interface_declaration",
    "enum_declaration",
    "record_declaration",
    "annotation_type_declaration",
};

const java_spec: LanguageSpec = .{
    .functions = &.{
        "method_declaration",
        "constructor_declaration",
        "compact_constructor_declaration",
    },
    .branches = &java_branches,
    .nesting = &java_nesting,
    .catches = &.{"catch_clause"},
    .binary_nodes = &.{"binary_expression"},
    .boolean_operators = &.{ "&&", "||" },
    .containers = &java_containers,
    .bindings = &.{},
    .parameter_containers = &.{"formal_parameters"},
    .body_nodes = &.{ "block", "constructor_body" },
    .visibility = .java_modifiers,
};

const ruby_branches = [_][]const u8{
    "if",
    "unless",
    "elsif",
    "if_modifier",
    "unless_modifier",
    "while",
    "until",
    "while_modifier",
    "until_modifier",
    "for",
    "when",
    "rescue",
    "rescue_modifier",
    "conditional",
};

const ruby_nesting = [_][]const u8{
    "if",
    "unless",
    "case",
    "while",
    "until",
    "for",
    "rescue",
};

const ruby_spec: LanguageSpec = .{
    .functions = &.{ "method", "singleton_method" },
    .branches = &ruby_branches,
    .nesting = &ruby_nesting,
    .catches = &.{"rescue"},
    .binary_nodes = &.{"binary"},
    .boolean_operators = &.{ "&&", "||", "and", "or" },
    .containers = &.{ "class", "module", "singleton_class" },
    .bindings = &.{},
    .parameter_containers = &.{"method_parameters"},
    .body_nodes = &.{"body_statement"},
    .visibility = .ruby_default,
};

const zig_branches = [_][]const u8{
    "if_statement",
    "if_expression",
    "if_type_expression",
    "for_statement",
    "for_expression",
    "while_statement",
    "while_expression",
    "switch_case",
    "catch_expression",
};

const zig_nesting = [_][]const u8{
    "if_statement",
    "if_expression",
    "for_statement",
    "for_expression",
    "while_statement",
    "while_expression",
    "switch_expression",
    "catch_expression",
};

const zig_spec: LanguageSpec = .{
    .functions = &.{"function_declaration"},
    .branches = &zig_branches,
    .nesting = &zig_nesting,
    .catches = &.{"catch_expression"},
    .binary_nodes = &.{"binary_expression"},
    .boolean_operators = &.{ "and", "or", "orelse" },
    .containers = &.{"variable_declaration"},
    .bindings = &.{},
    .parameter_containers = &.{"parameters"},
    .body_nodes = &.{ "block", "block_expression" },
    .visibility = .zig_pub,
};

const goose_spec: LanguageSpec = .{
    .functions = &.{"function_declaration"},
    .branches = &.{
        "if_expression",
        "for_expression",
        "while_expression",
        "loop_expression",
        "match_arm",
        "guard_statement",
    },
    .nesting = &.{
        "if_expression",
        "for_expression",
        "while_expression",
        "loop_expression",
        "match_expression",
    },
    .catches = &.{},
    .binary_nodes = &.{"binary_expression"},
    .boolean_operators = &.{ "&&", "||", "and", "or" },
    .containers = &.{ "struct_declaration", "enum_declaration", "namespace_declaration" },
    .bindings = &.{},
    .parameter_containers = &.{"parameter_list"},
    .body_nodes = &.{"block"},
    .visibility = .goose_export,
};

const export_statement_kind = "export_statement";

const export_wrappers = [_][]const u8{
    "export_statement",
    "lexical_declaration",
    "variable_declaration",
    "variable_declarator",
    "assignment_expression",
};

const visibility_containers = [_][]const u8{
    "modifiers",
    "accessibility_modifier",
    "function_modifier",
};

const comment_kinds = [_][]const u8{ "comment", "line_comment", "block_comment" };

const ruby_visibility_markers = [_][]const u8{ "private", "protected", "public" };

const visibility_public_token = "\x01pub";

const visibility_private_token = "\x01priv";

const token_separator: u8 = 0x1f;

const block_kinds = [_][]const u8{
    "statement_block",
    "block",
    "block_expression",
    "body_statement",
    "constructor_body",
};

const name_kinds = [_][]const u8{
    "identifier",
    "type_identifier",
    "constant",
    "property_identifier",
    "field_identifier",
    "declaration_name",
    "name",
};

const name_fields = [_][]const u8{ "name", "key", "property", "left" };

pub fn specFor(language: ts_runtime.Language) *const LanguageSpec {
    return switch (language) {
        .typescript => &typescript_spec,
        .tsx => &tsx_spec,
        .javascript => &javascript_spec,
        .java => &java_spec,
        .ruby => &ruby_spec,
        .zig => &zig_spec,
        .goose => &goose_spec,
    };
}

const Frame = struct {
    node: ts_runtime.Node,
    parent: ts_runtime.Node,
    container: []const u8 = "",
    binding: []const u8 = "",
    exported: bool = false,
    visibility_marker: []const u8 = "",
    depth: u32 = 0,
};

pub fn extractFunctionsAlloc(
    allocator: std.mem.Allocator,
    language: ts_runtime.Language,
    source: []const u8,
) ![]FunctionRecord {
    std.debug.assert(source.len <= max_file_bytes);
    const spec = specFor(language);
    var parser = try ts_runtime.Parser.init(language);
    defer parser.deinit();
    var tree = try parser.parse(source);
    defer tree.deinit();
    var records: std.ArrayList(FunctionRecord) = .empty;
    errdefer records.deinit(allocator);
    errdefer freeRecordSlices(allocator, records.items);
    var containers: std.ArrayList([]const u8) = .empty;
    defer containers.deinit(allocator);
    defer freeContainerNames(allocator, containers.items);
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .node = tree.root(), .parent = ts_runtime.null_node });
    var visited: usize = 0;
    while (stack.pop()) |frame| {
        std.debug.assert(!frame.node.isNull());
        visited += 1;
        if (visited > max_ast_nodes) break;
        if (kindIn(spec.functions, frame.node.kind())) {
            if (records.items.len >= max_functions) break;
            const record = try recordForFrameAlloc(allocator, language, spec, frame, source);
            records.append(allocator, record) catch |err| {
                freeFunctionRecord(allocator, record);
                return err;
            };
        }
        if (frame.depth >= max_ast_depth) continue;
        try descendFrameAlloc(allocator, &stack, spec, frame, &containers, source);
    }
    return records.toOwnedSlice(allocator);
}

fn recordForFrameAlloc(
    allocator: std.mem.Allocator,
    language: ts_runtime.Language,
    spec: *const LanguageSpec,
    frame: Frame,
    source: []const u8,
) !FunctionRecord {
    std.debug.assert(!frame.node.isNull());
    std.debug.assert(kindIn(spec.functions, frame.node.kind()));
    const name = try functionNameAlloc(allocator, frame, source);
    errdefer allocator.free(name);
    const start_node = decoratedStart(frame.node, frame.parent);
    const is_public = isPublicFunction(spec, frame, source);
    const signature = try normalizedSignatureAlloc(
        allocator,
        spec,
        start_node,
        frame.node,
        source,
        is_public,
    );
    errdefer allocator.free(signature);
    const position = lineRange(start_node, frame.node);
    std.debug.assert(position.end >= position.start);
    const metrics = measureFunction(language, spec, frame.node, source);
    return .{
        .name = name,
        .signature = signature,
        .startLine = position.start,
        .endLine = position.end,
        .cyclomatic = metrics.cyclomatic,
        .maxNesting = metrics.maxNesting,
        .lineCount = position.count,
        .paramCount = paramCount(spec, frame.node),
        .isPublic = is_public,
        .signatureHash = signatureHash(signature),
        .emptyCatchCount = metrics.emptyCatchCount,
        .firstEmptyCatchLine = metrics.firstEmptyCatchLine,
    };
}

fn freeFunctionRecord(allocator: std.mem.Allocator, record: FunctionRecord) void {
    std.debug.assert(record.name.len > 0);
    allocator.free(record.name);
    if (record.signature.len > 0) allocator.free(record.signature);
}

fn descendFrameAlloc(
    allocator: std.mem.Allocator,
    stack: *std.ArrayList(Frame),
    spec: *const LanguageSpec,
    frame: Frame,
    containers: *std.ArrayList([]const u8),
    source: []const u8,
) !void {
    std.debug.assert(!frame.node.isNull());
    std.debug.assert(frame.depth < max_ast_depth);
    const kind = frame.node.kind();
    const container = try ownContainerAlloc(allocator, spec, frame, containers, source);
    const binding = if (kindIn(spec.bindings, kind))
        declarationName(frame.node, source)
    else
        null;
    const exported = std.mem.eql(u8, kind, export_statement_kind) or
        (frame.exported and kindIn(&export_wrappers, kind));
    const marker = if (std.mem.eql(u8, kind, "call"))
        rubyVisibilityMarker(frame.node, source)
    else
        "";
    const count = frame.node.namedChildCount();
    var index = count;
    while (index > 0) {
        index -= 1;
        if (stack.items.len >= max_traversal_stack) break;
        const child = frame.node.namedChild(index);
        if (child.isNull()) continue;
        if (isCommentKind(child.kind())) continue;
        try stack.append(allocator, .{
            .node = child,
            .parent = frame.node,
            .container = container orelse frame.container,
            .binding = binding orelse "",
            .exported = exported,
            .visibility_marker = if (marker.len > 0) marker else frame.visibility_marker,
            .depth = frame.depth + 1,
        });
    }
}

fn ownContainerAlloc(
    allocator: std.mem.Allocator,
    spec: *const LanguageSpec,
    frame: Frame,
    containers: *std.ArrayList([]const u8),
    source: []const u8,
) !?[]const u8 {
    std.debug.assert(!frame.node.isNull());
    std.debug.assert(frame.depth < max_ast_depth);
    const kind = frame.node.kind();
    if (!kindIn(spec.containers, kind)) return null;
    const name = declarationName(frame.node, source) orelse return null;
    const qualified = try qualifiedNameAlloc(allocator, frame.container, name);
    containers.append(allocator, qualified) catch |err| {
        allocator.free(qualified);
        return err;
    };
    return qualified;
}

pub fn freeFunctions(allocator: std.mem.Allocator, records: []const FunctionRecord) void {
    std.debug.assert(records.len <= max_functions);
    freeRecordSlices(allocator, records);
    if (records.len > 0) allocator.free(records);
}

fn freeRecordSlices(allocator: std.mem.Allocator, records: []const FunctionRecord) void {
    std.debug.assert(records.len <= max_functions);
    for (records) |record| {
        allocator.free(record.name);
        if (record.signature.len > 0) allocator.free(record.signature);
    }
}

fn freeContainerNames(allocator: std.mem.Allocator, names: []const []const u8) void {
    std.debug.assert(names.len <= max_ast_nodes);
    for (names) |name| allocator.free(name);
}

const MeasureFrame = struct {
    node: ts_runtime.Node,
    parent: ts_runtime.Node,
    depth: u32,
};

const else_clause_kind = "else_clause";

fn measureFunction(
    language: ts_runtime.Language,
    spec: *const LanguageSpec,
    node: ts_runtime.Node,
    source: []const u8,
) Metrics {
    std.debug.assert(!node.isNull());
    std.debug.assert(source.len > 0);
    var metrics: Metrics = .{};
    var stack: [max_measure_stack]MeasureFrame = undefined;
    var length: usize = 0;
    pushMeasureChildren(&stack, &length, node, 0);
    var visited: usize = 0;
    while (length > 0) {
        length -= 1;
        const frame = stack[length];
        visited += 1;
        if (visited > max_ast_nodes) break;
        const kind = frame.node.kind();
        if (kindIn(spec.functions, kind)) continue;
        var depth = frame.depth;
        if (kindIn(spec.nesting, kind) and !isFlattenedBranch(language, frame)) {
            depth +|= 1;
            if (depth > metrics.maxNesting) metrics.maxNesting = depth;
        }
        if (kindIn(spec.branches, kind)) metrics.cyclomatic +|= 1;
        if (kindIn(spec.binary_nodes, kind) and hasBooleanOperator(spec, frame.node, source)) {
            metrics.cyclomatic +|= 1;
        }
        if (kindIn(spec.catches, kind) and catchBodyEmpty(language, spec, frame.node)) {
            metrics.emptyCatchCount +|= 1;
            if (metrics.firstEmptyCatchLine == 0) {
                metrics.firstEmptyCatchLine = frame.node.startPoint().row + 1;
            }
        }
        pushMeasureChildren(&stack, &length, frame.node, depth);
    }
    return metrics;
}

fn isFlattenedBranch(language: ts_runtime.Language, frame: MeasureFrame) bool {
    std.debug.assert(!frame.node.isNull());
    std.debug.assert(!frame.parent.isNull());
    const parent_kind = frame.parent.kind();
    if (std.mem.eql(u8, parent_kind, else_clause_kind)) return true;
    if (language != .java) return false;
    if (!std.mem.eql(u8, parent_kind, "if_statement")) return false;
    const alternative = frame.parent.childByFieldName("alternative");
    if (alternative.isNull()) return false;
    return sameNode(alternative, frame.node);
}

fn pushMeasureChildren(
    stack: []MeasureFrame,
    length: *usize,
    node: ts_runtime.Node,
    depth: u32,
) void {
    std.debug.assert(!node.isNull());
    std.debug.assert(length.* <= stack.len);
    const count = node.namedChildCount();
    var index = count;
    while (index > 0) {
        index -= 1;
        if (length.* >= stack.len) return;
        const child = node.namedChild(index);
        if (child.isNull()) continue;
        if (isCommentKind(child.kind())) continue;
        stack[length.*] = .{ .node = child, .parent = node, .depth = depth };
        length.* += 1;
    }
}

fn catchBodyEmpty(
    language: ts_runtime.Language,
    spec: *const LanguageSpec,
    node: ts_runtime.Node,
) bool {
    std.debug.assert(!node.isNull());
    return switch (language) {
        .ruby => rubyRescueEmpty(node),
        .zig => blockBodyEmpty(lastNamedChild(node)),
        else => blockBodyEmpty(lastBlockChild(spec, node)),
    };
}

fn lastBlockChild(spec: *const LanguageSpec, node: ts_runtime.Node) ts_runtime.Node {
    std.debug.assert(!node.isNull());
    var found = ts_runtime.null_node;
    const count = node.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.namedChild(index);
        if (child.isNull()) continue;
        if (!kindIn(spec.body_nodes, child.kind()) and
            !kindIn(&block_kinds, child.kind())) continue;
        found = child;
    }
    std.debug.assert(found.isNull() or found.endByte() <= node.endByte());
    return found;
}

fn blockBodyEmpty(body: ts_runtime.Node) bool {
    if (body.isNull()) return false;
    if (!kindIn(&block_kinds, body.kind())) return false;
    const count = body.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = body.namedChild(index);
        if (child.isNull()) continue;
        if (isCommentKind(child.kind())) continue;
        return false;
    }
    return true;
}

fn rubyRescueEmpty(node: ts_runtime.Node) bool {
    std.debug.assert(!node.isNull());
    std.debug.assert(node.endByte() >= node.startByte());
    const count = node.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.namedChild(index);
        const kind = child.kind();
        if (isCommentKind(kind)) continue;
        if (std.mem.eql(u8, kind, "exceptions")) continue;
        if (std.mem.eql(u8, kind, "exception_variable")) continue;
        if (std.mem.eql(u8, kind, "body_statement")) {
            if (!blockBodyEmpty(child)) return false;
            continue;
        }
        return false;
    }
    return true;
}

fn hasBooleanOperator(spec: *const LanguageSpec, node: ts_runtime.Node, source: []const u8) bool {
    std.debug.assert(!node.isNull());
    std.debug.assert(source.len > 0);
    const count = node.childCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.child(index);
        if (child.isNull()) continue;
        const text = nodeText(source, child);
        if (kindIn(spec.boolean_operators, text)) return true;
    }
    return false;
}

fn signatureHash(signature: []const u8) u64 {
    std.debug.assert(signature.len > 0);
    return std.hash.Wyhash.hash(0, signature);
}

fn normalizedSignatureAlloc(
    allocator: std.mem.Allocator,
    spec: *const LanguageSpec,
    start_node: ts_runtime.Node,
    node: ts_runtime.Node,
    source: []const u8,
    is_public: bool,
) ![]u8 {
    std.debug.assert(!node.isNull());
    const body = bodyNode(spec, node);
    const node_end: usize = @min(@as(usize, node.endByte()), source.len);
    const header_end: usize = if (body) |body_node|
        @min(@as(usize, body_node.startByte()), source.len)
    else
        node_end;
    std.debug.assert(header_end <= source.len);
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);
    if (!sameNode(start_node, node)) {
        const start: usize = @min(@as(usize, start_node.startByte()), source.len);
        const end: usize = @min(@as(usize, start_node.endByte()), source.len);
        try appendHeaderTokens(allocator, &buffer, start_node, start, end, source);
    }
    const start: usize = @min(@as(usize, node.startByte()), source.len);
    try appendHeaderTokens(allocator, &buffer, node, start, header_end, source);
    dropTrailingCommas(&buffer);
    const visibility = if (is_public) visibility_public_token else visibility_private_token;
    try buffer.appendSlice(allocator, visibility);
    return buffer.toOwnedSlice(allocator);
}

fn dropTrailingCommas(buffer: *std.ArrayList(u8)) void {
    var write: usize = 0;
    var index: usize = 0;
    while (index < buffer.items.len) : (index += 1) {
        const byte = buffer.items[index];
        if (byte == ',') {
            const next = index + 1;
            if (next < buffer.items.len and isClosingDelimiter(buffer.items[next])) continue;
        }
        buffer.items[write] = byte;
        write += 1;
    }
    buffer.shrinkRetainingCapacity(write);
}

fn isClosingDelimiter(byte: u8) bool {
    return byte == ')' or byte == ']' or byte == '}';
}

fn appendHeaderTokens(
    allocator: std.mem.Allocator,
    buffer: *std.ArrayList(u8),
    root: ts_runtime.Node,
    start: usize,
    end: usize,
    source: []const u8,
) !void {
    std.debug.assert(!root.isNull());
    std.debug.assert(start <= source.len);
    std.debug.assert(end <= source.len);
    if (end <= start) return;
    var stack: std.ArrayList(ts_runtime.Node) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);
    while (stack.pop()) |current| {
        if (current.isNull()) continue;
        if (isCommentKind(current.kind())) continue;
        const current_start: usize = @min(@as(usize, current.startByte()), source.len);
        const current_end: usize = @min(@as(usize, current.endByte()), source.len);
        if (current_end <= start or current_start >= end) continue;
        const count = current.childCount();
        if (count == 0) {
            if (current_start < start or current_end > end) continue;
            const text = source[current_start..current_end];
            if (isBlankText(text)) continue;
            try appendToken(allocator, buffer, text);
            continue;
        }
        var index = count;
        while (index > 0) {
            index -= 1;
            if (stack.items.len >= max_traversal_stack) break;
            try stack.append(allocator, current.child(index));
        }
    }
}

fn appendToken(
    allocator: std.mem.Allocator,
    buffer: *std.ArrayList(u8),
    text: []const u8,
) !void {
    std.debug.assert(text.len > 0);
    std.debug.assert(buffer.items.len <= max_file_bytes);
    if (buffer.items.len > 0 and
        isWordByte(buffer.items[buffer.items.len - 1]) and isWordByte(text[0]))
    {
        try buffer.append(allocator, token_separator);
    }
    try buffer.appendSlice(allocator, text);
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn isBlankText(text: []const u8) bool {
    for (text) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') continue;
        return false;
    }
    return true;
}

fn decoratedStart(node: ts_runtime.Node, parent: ts_runtime.Node) ts_runtime.Node {
    std.debug.assert(!node.isNull());
    if (parent.isNull()) return node;
    std.debug.assert(parent.namedChildCount() > 0);
    const count = parent.namedChildCount();
    var position: ?u32 = null;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (sameNode(parent.namedChild(index), node)) {
            position = index;
            break;
        }
    }
    var cursor = position orelse return node;
    var result = node;
    while (cursor > 0) {
        const previous = parent.namedChild(cursor - 1);
        if (!std.mem.eql(u8, previous.kind(), "decorator")) break;
        if (previous.endByte() > node.startByte()) break;
        result = previous;
        cursor -= 1;
    }
    return result;
}

fn bodyNode(spec: *const LanguageSpec, node: ts_runtime.Node) ?ts_runtime.Node {
    std.debug.assert(!node.isNull());
    std.debug.assert(spec.body_nodes.len > 0);
    const field = node.childByFieldName("body");
    if (!field.isNull()) return field;
    const count = node.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.namedChild(index);
        if (child.isNull()) continue;
        if (kindIn(spec.body_nodes, child.kind())) return child;
    }
    return null;
}

fn paramCount(spec: *const LanguageSpec, node: ts_runtime.Node) u32 {
    std.debug.assert(!node.isNull());
    std.debug.assert(spec.parameter_containers.len > 0);
    const parameters = parametersNode(spec, node) orelse return 0;
    const count = parameters.namedChildCount();
    var total: u32 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = parameters.namedChild(index);
        if (child.isNull()) continue;
        if (isCommentKind(child.kind())) continue;
        total +|= 1;
    }
    return total;
}

fn parametersNode(spec: *const LanguageSpec, node: ts_runtime.Node) ?ts_runtime.Node {
    std.debug.assert(!node.isNull());
    std.debug.assert(spec.parameter_containers.len > 0);
    const field = node.childByFieldName("parameters");
    if (!field.isNull()) return field;
    const count = node.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.namedChild(index);
        if (child.isNull()) continue;
        if (kindIn(spec.parameter_containers, child.kind())) return child;
    }
    return null;
}

fn isPublicFunction(
    spec: *const LanguageSpec,
    frame: Frame,
    source: []const u8,
) bool {
    std.debug.assert(!frame.node.isNull());
    std.debug.assert(spec.functions.len > 0);
    return switch (spec.visibility) {
        .export_or_public => isScriptPublic(frame, source),
        .java_modifiers => hasTokenText(frame.node, source, "public"),
        .ruby_default => isRubyPublic(frame, source),
        .zig_pub => hasTokenText(frame.node, source, "pub") or
            hasTokenText(frame.node, source, "export"),
        .goose_export => hasTokenText(frame.node, source, "export") or
            hasTokenText(frame.node, source, "pub"),
    };
}

fn isScriptPublic(frame: Frame, source: []const u8) bool {
    std.debug.assert(!frame.node.isNull());
    if (frame.exported) return true;
    if (hasTokenText(frame.node, source, "public")) return true;
    const declaration = if (isScriptMemberKind(frame.parent.kind())) frame.parent else frame.node;
    if (!isScriptMemberKind(declaration.kind())) return false;
    if (hasTokenText(declaration, source, "private")) return false;
    if (hasTokenText(declaration, source, "protected")) return false;
    return true;
}

fn isScriptMemberKind(kind: []const u8) bool {
    std.debug.assert(kind.len > 0);
    return std.mem.eql(u8, kind, "method_definition") or
        std.mem.eql(u8, kind, "field_definition") or
        std.mem.eql(u8, kind, "public_field_definition");
}

fn isRubyPublic(frame: Frame, source: []const u8) bool {
    std.debug.assert(!frame.node.isNull());
    if (frame.visibility_marker.len > 0) {
        return std.mem.eql(u8, frame.visibility_marker, "public");
    }
    if (frame.parent.isNull()) return true;
    var marker: []const u8 = "";
    const count = frame.parent.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = frame.parent.namedChild(index);
        if (sameNode(child, frame.node)) break;
        if (!std.mem.eql(u8, child.kind(), "identifier")) continue;
        const text = std.mem.trim(u8, nodeText(source, child), " \t\r\n");
        if (isRubyVisibilityMarker(text)) marker = text;
    }
    return !std.mem.eql(u8, marker, "private") and
        !std.mem.eql(u8, marker, "protected");
}

fn isRubyVisibilityMarker(text: []const u8) bool {
    for (ruby_visibility_markers) |candidate| {
        if (std.mem.eql(u8, text, candidate)) return true;
    }
    return false;
}

fn rubyVisibilityMarker(node: ts_runtime.Node, source: []const u8) []const u8 {
    std.debug.assert(!node.isNull());
    const method = node.childByFieldName("method");
    if (method.isNull()) return "";
    const text = std.mem.trim(u8, nodeText(source, method), " \t\r\n");
    if (!isRubyVisibilityMarker(text)) return "";
    return text;
}

fn hasTokenText(node: ts_runtime.Node, source: []const u8, needle: []const u8) bool {
    std.debug.assert(needle.len > 0);
    std.debug.assert(source.len > 0);
    if (node.isNull()) return false;
    const count = node.childCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.child(index);
        if (child.isNull()) continue;
        const kind = child.kind();
        if (kindIn(&visibility_containers, kind) and
            hasTokenText(child, source, needle)) return true;
        if (std.mem.eql(u8, nodeText(source, child), needle)) return true;
    }
    return false;
}

fn functionNameAlloc(
    allocator: std.mem.Allocator,
    frame: Frame,
    source: []const u8,
) ![]const u8 {
    std.debug.assert(!frame.node.isNull());
    std.debug.assert(source.len > 0);
    const declared = declarationName(frame.node, source) orelse frame.binding;
    const name = if (declared.len > 0) declared else anonymous_function_name;
    return qualifiedNameAlloc(allocator, frame.container, name);
}

fn qualifiedNameAlloc(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    name: []const u8,
) ![]const u8 {
    std.debug.assert(name.len > 0);
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, name });
}

fn declarationName(node: ts_runtime.Node, source: []const u8) ?[]const u8 {
    std.debug.assert(!node.isNull());
    std.debug.assert(source.len > 0);
    for (name_fields) |field| {
        const candidate = node.childByFieldName(field);
        if (candidate.isNull()) continue;
        const text = std.mem.trim(u8, nodeText(source, candidate), " \t\r\n");
        if (text.len > 0) return text;
    }
    const count = node.namedChildCount();
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const child = node.namedChild(index);
        if (child.isNull()) continue;
        if (!kindIn(&name_kinds, child.kind())) continue;
        const text = std.mem.trim(u8, nodeText(source, child), " \t\r\n");
        if (text.len > 0) return text;
    }
    return null;
}

fn lineRange(
    start_node: ts_runtime.Node,
    end_node: ts_runtime.Node,
) struct { start: u32, end: u32, count: u32 } {
    std.debug.assert(!start_node.isNull());
    std.debug.assert(!end_node.isNull());
    const start: u32 = start_node.startPoint().row + 1;
    const end: u32 = end_node.endPoint().row + 1;
    return .{ .start = start, .end = @max(end, start), .count = (@max(end, start) - start) + 1 };
}

fn nodeText(source: []const u8, node: ts_runtime.Node) []const u8 {
    if (node.isNull()) return "";
    const start: usize = @min(@as(usize, node.startByte()), source.len);
    const end: usize = @min(@as(usize, node.endByte()), source.len);
    if (end <= start) return "";
    return source[start..end];
}

fn sameNode(left: ts_runtime.Node, right: ts_runtime.Node) bool {
    if (left.isNull() or right.isNull()) return false;
    return left.startByte() == right.startByte() and left.endByte() == right.endByte();
}

fn lastNamedChild(node: ts_runtime.Node) ts_runtime.Node {
    if (node.isNull()) return ts_runtime.null_node;
    const count = node.namedChildCount();
    if (count == 0) return ts_runtime.null_node;
    return node.namedChild(count - 1);
}

fn isCommentKind(kind: []const u8) bool {
    return kindIn(&comment_kinds, kind);
}

fn kindIn(kinds: []const []const u8, kind: []const u8) bool {
    for (kinds) |candidate| {
        if (std.mem.eql(u8, candidate, kind)) return true;
    }
    return false;
}

pub const FileChangedLines = struct {
    path: []const u8,
    lines: []const u32,
};

pub fn parseChangedLinesAlloc(
    allocator: std.mem.Allocator,
    patch: []const u8,
) ![]FileChangedLines {
    var files: std.ArrayList(FileChangedLines) = .empty;
    errdefer files.deinit(allocator);
    errdefer freeChangedLineSlices(allocator, files.items);
    var lines: std.ArrayList(u32) = .empty;
    errdefer lines.deinit(allocator);
    var path: ?[]u8 = null;
    errdefer if (path) |owned| allocator.free(owned);
    var hunk_new_line: u32 = 0;
    var hunk_start: u32 = 0;
    var hunk_added: u32 = 0;
    var in_hunk = false;
    var iterator = std.mem.splitScalar(u8, patch, '\n');
    while (iterator.next()) |line| {
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            try flushHunk(allocator, &lines, in_hunk, hunk_added, hunk_start);
            in_hunk = false;
            try flushChangedFile(allocator, &files, &lines, &path);
            continue;
        }
        if (std.mem.startsWith(u8, line, "+++ ")) {
            try flushHunk(allocator, &lines, in_hunk, hunk_added, hunk_start);
            in_hunk = false;
            if (path) |owned| {
                allocator.free(owned);
                path = null;
            }
            path = try patchFilePathAlloc(allocator, line[4..]);
            if (path.?.len == 0) lines.clearRetainingCapacity();
            continue;
        }
        if (std.mem.startsWith(u8, line, "@@ ")) {
            try flushHunk(allocator, &lines, in_hunk, hunk_added, hunk_start);
            const header = parseHunkHeader(line) orelse {
                in_hunk = false;
                continue;
            };
            hunk_new_line = header.new_start;
            hunk_start = header.new_start;
            hunk_added = 0;
            in_hunk = true;
            continue;
        }
        if (!in_hunk) continue;
        if (line.len == 0) {
            try flushHunk(allocator, &lines, in_hunk, hunk_added, hunk_start);
            in_hunk = false;
            continue;
        }
        switch (line[0]) {
            '+' => {
                if (path != null and path.?.len > 0 and lines.items.len < max_changed_lines) {
                    try lines.append(allocator, hunk_new_line);
                }
                hunk_new_line +|= 1;
                hunk_added +|= 1;
            },
            '-', '\\' => {},
            ' ' => hunk_new_line +|= 1,
            else => {
                try flushHunk(allocator, &lines, in_hunk, hunk_added, hunk_start);
                in_hunk = false;
            },
        }
    }
    try flushHunk(allocator, &lines, in_hunk, hunk_added, hunk_start);
    try flushChangedFile(allocator, &files, &lines, &path);
    std.debug.assert(path == null);
    std.debug.assert(lines.items.len == 0);
    std.debug.assert(files.items.len <= max_changed_files);
    return files.toOwnedSlice(allocator);
}

fn flushHunk(
    allocator: std.mem.Allocator,
    lines: *std.ArrayList(u32),
    in_hunk: bool,
    hunk_added: u32,
    hunk_start: u32,
) !void {
    std.debug.assert(lines.items.len <= max_changed_lines);
    std.debug.assert(hunk_added <= max_changed_lines);
    if (!in_hunk) return;
    if (hunk_added > 0) return;
    if (hunk_start == 0) return;
    if (lines.items.len >= max_changed_lines) return;
    try lines.append(allocator, hunk_start);
}

fn flushChangedFile(
    allocator: std.mem.Allocator,
    files: *std.ArrayList(FileChangedLines),
    lines: *std.ArrayList(u32),
    path: *?[]u8,
) !void {
    std.debug.assert(files.items.len <= max_changed_files);
    const owned_path = path.* orelse {
        lines.clearRetainingCapacity();
        return;
    };
    path.* = null;
    if (owned_path.len == 0) {
        allocator.free(owned_path);
        lines.clearRetainingCapacity();
        return;
    }
    std.debug.assert(owned_path.len <= max_file_bytes);
    if (files.items.len >= max_changed_files) {
        allocator.free(owned_path);
        lines.clearRetainingCapacity();
        return;
    }
    errdefer allocator.free(owned_path);
    std.mem.sort(u32, lines.items, {}, std.sort.asc(u32));
    var write: usize = 0;
    for (lines.items, 0..) |value, index| {
        if (index > 0 and lines.items[write - 1] == value) continue;
        lines.items[write] = value;
        write += 1;
    }
    lines.shrinkRetainingCapacity(write);
    const owned = try lines.toOwnedSlice(allocator);
    lines.* = .empty;
    errdefer allocator.free(owned);
    try files.append(allocator, .{ .path = owned_path, .lines = owned });
}

fn patchFilePathAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    std.debug.assert(std.mem.indexOfScalar(u8, raw, '\n') == null);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const scratch = try allocator.alloc(u8, text.len);
    defer allocator.free(scratch);
    const decoded = diff_heuristics.decodePatchPath(text, scratch);
    return allocator.dupe(u8, decoded);
}

fn parseHunkHeader(line: []const u8) ?struct { new_start: u32 } {
    std.debug.assert(line.len >= 4);
    std.debug.assert(line.len <= max_file_bytes);
    var index: usize = 2;
    while (index < line.len) : (index += 1) {
        if (line[index] == '@') return null;
        if (line[index] == '+') break;
    }
    if (index >= line.len) return null;
    index += 1;
    var value: u32 = 0;
    var digits: usize = 0;
    while (index < line.len) : (index += 1) {
        const byte = line[index];
        if (byte < '0' or byte > '9') break;
        value = value *| 10 +| (byte - '0');
        digits += 1;
    }
    if (digits == 0) return null;
    return .{ .new_start = value };
}

pub fn freeChangedLines(allocator: std.mem.Allocator, files: []const FileChangedLines) void {
    std.debug.assert(files.len <= max_changed_files);
    freeChangedLineSlices(allocator, files);
    if (files.len > 0) allocator.free(files);
}

fn freeChangedLineSlices(allocator: std.mem.Allocator, files: []const FileChangedLines) void {
    std.debug.assert(files.len <= max_changed_files);
    for (files) |file| {
        std.debug.assert(file.path.len > 0);
        allocator.free(file.path);
        if (file.lines.len > 0) allocator.free(file.lines);
    }
}

pub fn diffFunctionsAlloc(
    allocator: std.mem.Allocator,
    before: []const FunctionRecord,
    after: []const FunctionRecord,
    changed_new_lines: []const u32,
) ![]scorer.RawFunction {
    std.debug.assert(before.len <= max_functions);
    std.debug.assert(after.len <= max_functions);
    std.debug.assert(changed_new_lines.len <= max_changed_lines);
    const matches = try matchBeforeAlloc(allocator, before, after);
    defer allocator.free(matches);
    var deltas: std.ArrayList(scorer.RawFunction) = .empty;
    errdefer deltas.deinit(allocator);
    errdefer freeDeltaNames(allocator, deltas.items);
    for (after, 0..) |current, index| {
        if (deltas.items.len >= max_functions) break;
        const previous = matches[index];
        if (previous) |prior| {
            if (!keepDelta(prior, current, changed_new_lines)) continue;
        }
        const name = try allocator.dupe(u8, current.name);
        errdefer allocator.free(name);
        const prior_cyclomatic = if (previous) |item| item.cyclomatic else 0;
        const prior_nesting = if (previous) |item| item.maxNesting else 0;
        const prior_lines = if (previous) |item| item.lineCount else 0;
        const prior_params = if (previous) |item| item.paramCount else 0;
        const prior_catches = if (previous) |item| item.emptyCatchCount else 0;
        const prior_public = if (previous) |item| item.isPublic else false;
        const signature_changed = if (previous) |item|
            item.signatureHash != current.signatureHash
        else
            false;
        try deltas.append(allocator, .{
            .name = name,
            .startLine = current.startLine,
            .endLine = current.endLine,
            .cyclomaticBefore = prior_cyclomatic,
            .cyclomaticAfter = current.cyclomatic,
            .maxNestingBefore = prior_nesting,
            .maxNestingAfter = current.maxNesting,
            .lineCountBefore = prior_lines,
            .lineCountAfter = current.lineCount,
            .paramCountBefore = prior_params,
            .paramCountAfter = current.paramCount,
            .signatureChanged = signature_changed,
            .isPublic = current.isPublic,
            .isPublicBefore = prior_public,
            .emptyCatchAdded = current.emptyCatchCount -| prior_catches,
            .emptyCatchLine = if (current.emptyCatchCount > prior_catches)
                current.firstEmptyCatchLine
            else
                0,
        });
    }
    return deltas.toOwnedSlice(allocator);
}

pub fn freeDeltas(allocator: std.mem.Allocator, deltas: []const scorer.RawFunction) void {
    std.debug.assert(deltas.len <= max_functions);
    freeDeltaNames(allocator, deltas);
    if (deltas.len > 0) allocator.free(deltas);
}

fn freeDeltaNames(allocator: std.mem.Allocator, deltas: []const scorer.RawFunction) void {
    std.debug.assert(deltas.len <= max_functions);
    for (deltas) |delta| allocator.free(delta.name);
}

const MatchPair = struct {
    after: usize,
    before: usize,
    distance: usize,
    arity_equal: bool,
};

fn matchBeforeAlloc(
    allocator: std.mem.Allocator,
    before: []const FunctionRecord,
    after: []const FunctionRecord,
) ![]?FunctionRecord {
    std.debug.assert(before.len <= max_functions);
    std.debug.assert(after.len <= max_functions);
    const matches = try allocator.alloc(?FunctionRecord, after.len);
    errdefer allocator.free(matches);
    @memset(matches, null);
    const used = try allocator.alloc(bool, before.len);
    defer allocator.free(used);
    @memset(used, false);
    matchExactIdentity(before, after, matches, used);
    var unmatched: usize = 0;
    for (matches) |match| {
        if (match == null) unmatched += 1;
    }
    std.debug.assert(unmatched <= after.len);
    if (unmatched == 0 or before.len == 0) return matches;
    var pairs = try collectMatchPairsAlloc(allocator, before, after, matches, used);
    defer pairs.deinit(allocator);
    std.mem.sort(MatchPair, pairs.items, {}, matchPairLessThan);
    for (pairs.items) |pair| {
        if (matches[pair.after] != null) continue;
        if (used[pair.before]) continue;
        matches[pair.after] = before[pair.before];
        used[pair.before] = true;
    }
    return matches;
}

fn matchExactIdentity(
    before: []const FunctionRecord,
    after: []const FunctionRecord,
    matches: []?FunctionRecord,
    used: []bool,
) void {
    std.debug.assert(matches.len == after.len);
    std.debug.assert(used.len == before.len);
    for (after, 0..) |current, index| {
        for (before, 0..) |candidate, cursor| {
            if (used[cursor]) continue;
            if (!std.mem.eql(u8, candidate.name, current.name)) continue;
            if (candidate.signatureHash != current.signatureHash) continue;
            matches[index] = candidate;
            used[cursor] = true;
            break;
        }
    }
}

fn collectMatchPairsAlloc(
    allocator: std.mem.Allocator,
    before: []const FunctionRecord,
    after: []const FunctionRecord,
    matches: []const ?FunctionRecord,
    used: []const bool,
) !std.ArrayList(MatchPair) {
    std.debug.assert(matches.len == after.len);
    std.debug.assert(used.len == before.len);
    var longest: usize = 0;
    for (before) |record| longest = @max(longest, record.signature.len);
    for (after) |record| longest = @max(longest, record.signature.len);
    const width = @min(longest, max_distance_bytes) + 1;
    const previous_row = try allocator.alloc(usize, width);
    defer allocator.free(previous_row);
    const current_row = try allocator.alloc(usize, width);
    defer allocator.free(current_row);
    var distance_budget: usize = max_distance_pairs;
    var pairs: std.ArrayList(MatchPair) = .empty;
    errdefer pairs.deinit(allocator);
    const budget = @min(before.len *| after.len, max_match_pairs);
    for (after, 0..) |current, index| {
        if (matches[index] != null) continue;
        if (pairs.items.len >= budget) break;
        for (before, 0..) |candidate, cursor| {
            if (used[cursor]) continue;
            if (!std.mem.eql(u8, candidate.name, current.name)) continue;
            if (pairs.items.len >= budget) break;
            const distance = signatureDistance(
                previous_row,
                current_row,
                candidate.signature,
                current.signature,
                &distance_budget,
            );
            const arity_equal = candidate.paramCount == current.paramCount;
            try pairs.append(allocator, .{
                .after = index,
                .before = cursor,
                .distance = distance,
                .arity_equal = arity_equal,
            });
        }
    }
    std.debug.assert(pairs.items.len <= max_match_pairs);
    return pairs;
}

fn matchPairLessThan(_: void, left: MatchPair, right: MatchPair) bool {
    std.debug.assert(left.after < max_functions);
    std.debug.assert(right.before < max_functions);
    if (left.arity_equal != right.arity_equal) return left.arity_equal;
    if (left.distance != right.distance) return left.distance < right.distance;
    if (left.after != right.after) return left.after < right.after;
    return left.before < right.before;
}

fn signatureDistance(
    previous_row: []usize,
    current_row: []usize,
    left: []const u8,
    right: []const u8,
    budget: *usize,
) usize {
    std.debug.assert(budget.* <= max_distance_pairs);
    std.debug.assert(left.len <= max_file_bytes);
    if (budget.* == 0) return approximateDistance(left, right);
    if (left.len >= previous_row.len) return approximateDistance(left, right);
    if (right.len >= previous_row.len) return approximateDistance(left, right);
    budget.* -= 1;
    return editDistance(previous_row, current_row, left, right);
}

fn approximateDistance(left: []const u8, right: []const u8) usize {
    std.debug.assert(left.len <= max_file_bytes);
    std.debug.assert(right.len <= max_file_bytes);
    return @max(left.len, right.len) - commonPrefix(left, right);
}

fn editDistance(
    previous_row: []usize,
    current_row: []usize,
    left: []const u8,
    right: []const u8,
) usize {
    std.debug.assert(previous_row.len > right.len);
    std.debug.assert(previous_row.len == current_row.len);
    for (0..right.len + 1) |column| previous_row[column] = column;
    for (left, 0..) |left_byte, row| {
        current_row[0] = row + 1;
        for (right, 0..) |right_byte, column| {
            const substitution = previous_row[column] +
                @as(usize, @intFromBool(left_byte != right_byte));
            const deletion = previous_row[column + 1] + 1;
            const insertion = current_row[column] + 1;
            current_row[column + 1] = @min(@min(substitution, deletion), insertion);
        }
        @memcpy(previous_row[0 .. right.len + 1], current_row[0 .. right.len + 1]);
    }
    return previous_row[right.len];
}

fn commonPrefix(left: []const u8, right: []const u8) usize {
    std.debug.assert(left.len <= max_file_bytes);
    const length = @min(left.len, right.len);
    var index: usize = 0;
    while (index < length) : (index += 1) {
        if (left[index] != right[index]) break;
    }
    return index;
}

fn keepDelta(before: FunctionRecord, after: FunctionRecord, changed_new_lines: []const u32) bool {
    std.debug.assert(after.startLine > 0);
    std.debug.assert(after.endLine >= after.startLine);
    if (before.cyclomatic != after.cyclomatic) return true;
    if (before.maxNesting != after.maxNesting) return true;
    if (before.lineCount != after.lineCount) return true;
    if (before.paramCount != after.paramCount) return true;
    if (before.signatureHash != after.signatureHash) return true;
    if (before.isPublic != after.isPublic) return true;
    if (before.emptyCatchCount != after.emptyCatchCount) return true;
    for (changed_new_lines) |line| {
        if (line >= after.startLine and line <= after.endLine) return true;
    }
    return false;
}

pub const BaseBlobReason = enum { present, missing, too_large };

pub const BaseBlob = struct {
    path: []const u8,
    content: []const u8 = "",
    reason: BaseBlobReason = .missing,
};

pub const BaseBlobs = struct {
    output: []u8 = &.{},
    blobs: []const BaseBlob = &.{},

    pub fn deinit(self: *BaseBlobs, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        if (self.blobs.len > 0) allocator.free(self.blobs);
        self.* = .{};
    }

    pub fn contentFor(self: *const BaseBlobs, path: []const u8) ?[]const u8 {
        for (self.blobs) |blob| {
            if (!std.mem.eql(u8, blob.path, path)) continue;
            if (blob.reason != .present) return null;
            return blob.content;
        }
        return null;
    }

    pub fn reasonFor(self: *const BaseBlobs, path: []const u8) BaseBlobReason {
        for (self.blobs) |blob| {
            if (!std.mem.eql(u8, blob.path, path)) continue;
            return blob.reason;
        }
        return .missing;
    }
};

pub const BatchRunner = struct {
    context: ?*anyopaque = null,
    runFn: *const fn (
        ?*anyopaque,
        std.mem.Allocator,
        std.Io,
        []const []const u8,
        []const u8,
        []const u8,
        usize,
    ) anyerror![]u8 = runBatchGit,

    pub fn run(
        self: BatchRunner,
        allocator: std.mem.Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        stdin: []const u8,
        limit: usize,
    ) ![]u8 {
        std.debug.assert(argv.len > 0);
        std.debug.assert(cwd.len > 0);
        std.debug.assert(limit > 0);
        return self.runFn(self.context, allocator, io, argv, cwd, stdin, limit);
    }
};

pub fn fetchBaseBlobs(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_program: []const u8,
    repo_root: []const u8,
    base_sha: []const u8,
    paths: []const []const u8,
    runner: BatchRunner,
) !BaseBlobs {
    std.debug.assert(git_program.len > 0);
    std.debug.assert(repo_root.len > 0);
    std.debug.assert(base_sha.len > 0);
    std.debug.assert(paths.len <= max_batch_files);
    if (paths.len == 0) return .{};
    var stdin_bytes: std.ArrayList(u8) = .empty;
    defer stdin_bytes.deinit(allocator);
    for (paths) |path| {
        std.debug.assert(path.len > 0);
        const projected = stdin_bytes.items.len + base_sha.len + path.len + 2;
        if (projected > max_batch_stdin_bytes) return error.BatchTooLarge;
        try stdin_bytes.appendSlice(allocator, base_sha);
        try stdin_bytes.append(allocator, ':');
        try stdin_bytes.appendSlice(allocator, path);
        try stdin_bytes.append(allocator, '\n');
    }
    const argv = [_][]const u8{ git_program, "cat-file", "--batch" };
    const output = try runner.run(
        allocator,
        io,
        &argv,
        repo_root,
        stdin_bytes.items,
        max_batch_bytes,
    );
    errdefer allocator.free(output);
    const blobs = try parseBatchOutput(allocator, output, paths);
    return .{ .output = output, .blobs = blobs };
}

fn parseBatchOutput(
    allocator: std.mem.Allocator,
    output: []const u8,
    paths: []const []const u8,
) ![]const BaseBlob {
    std.debug.assert(paths.len <= max_batch_files);
    std.debug.assert(output.len <= max_batch_bytes);
    const blobs = try allocator.alloc(BaseBlob, paths.len);
    errdefer allocator.free(blobs);
    var cursor: usize = 0;
    for (paths, 0..) |path, index| {
        blobs[index] = .{ .path = path, .content = "", .reason = .missing };
        if (cursor >= output.len) continue;
        const header_end = std.mem.indexOfScalarPos(u8, output, cursor, '\n') orelse continue;
        const header = output[cursor..header_end];
        cursor = header_end + 1;
        if (std.mem.endsWith(u8, header, " missing")) continue;
        if (std.mem.endsWith(u8, header, " ambiguous")) continue;
        const size = headerSize(header) orelse continue;
        if (size > max_file_bytes) {
            blobs[index].reason = .too_large;
            cursor +|= size;
            if (cursor < output.len and output[cursor] == '\n') cursor += 1;
            continue;
        }
        if (cursor + size > output.len) continue;
        blobs[index] = .{
            .path = path,
            .content = output[cursor .. cursor + size],
            .reason = .present,
        };
        cursor += size;
        if (cursor < output.len and output[cursor] == '\n') cursor += 1;
    }
    return blobs;
}

fn headerSize(header: []const u8) ?usize {
    std.debug.assert(header.len <= max_file_bytes);
    var index = header.len;
    while (index > 0) {
        index -= 1;
        if (header[index] == ' ') break;
    }
    if (index == 0 or index + 1 >= header.len) return null;
    const digits = header[index + 1 ..];
    if (digits.len == 0) return null;
    const value = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (value > std.math.maxInt(usize)) return null;
    return @intCast(value);
}

const StdinWriter = struct {
    io: std.Io,
    file: std.Io.File,
    bytes: []const u8,

    fn run(self: *StdinWriter) void {
        self.file.writeStreamingAll(self.io, self.bytes) catch {};
        self.file.close(self.io);
    }
};

fn runBatchGit(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    stdin: []const u8,
    limit: usize,
) anyerror![]u8 {
    std.debug.assert(argv.len > 0);
    std.debug.assert(limit > 0);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var writer = StdinWriter{ .io = io, .file = child.stdin orelse {
        child.kill(io);
        return error.GitFailed;
    }, .bytes = stdin };
    child.stdin = null;
    const thread = std.Thread.spawn(.{}, StdinWriter.run, .{&writer}) catch |err| {
        child.kill(io);
        return err;
    };
    const stdout_file = child.stdout orelse {
        thread.join();
        child.kill(io);
        return error.GitFailed;
    };
    child.stdout = null;
    var buffer: [64 * 1024]u8 = undefined;
    var reader = stdout_file.readerStreaming(io, &buffer);
    const output = reader.interface.allocRemaining(allocator, .limited(limit)) catch |err| {
        thread.join();
        stdout_file.close(io);
        child.kill(io);
        return err;
    };
    thread.join();
    stdout_file.close(io);
    const term = child.wait(io) catch |err| {
        allocator.free(output);
        return err;
    };
    if (!term.success()) {
        allocator.free(output);
        return error.GitFailed;
    }
    return output;
}

pub const FileInput = struct {
    path: []const u8,
    basePath: []const u8 = "",
    status: review_git.FileStatus = .modified,
};

pub const FileFunctions = struct {
    path: []const u8,
    functions: []const scorer.RawFunction,
};

pub const AnalyzeOptions = struct {
    repo_root: []const u8,
    checkout_root: []const u8,
    base_sha: []const u8,
    git_program: []const u8 = "git",
    patch: []const u8 = "",
    files: []const FileInput,
    batch_runner: BatchRunner = .{},
};

pub fn analyzeFilesAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: AnalyzeOptions,
) ![]FileFunctions {
    std.debug.assert(options.repo_root.len > 0);
    std.debug.assert(options.checkout_root.len > 0);
    std.debug.assert(options.base_sha.len > 0);
    std.debug.assert(options.files.len <= max_batch_files);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();
    const changed = try parseChangedLinesAlloc(scratch_allocator, options.patch);
    const base_paths = try basePathsAlloc(scratch_allocator, options.files);
    var blobs = fetchBaseBlobs(
        scratch_allocator,
        io,
        options.git_program,
        options.repo_root,
        options.base_sha,
        base_paths,
        options.batch_runner,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => BaseBlobs{},
    };
    defer blobs.deinit(scratch_allocator);
    var result: std.ArrayList(FileFunctions) = .empty;
    errdefer result.deinit(allocator);
    errdefer freeFunctionDeltaSlices(allocator, result.items);
    for (options.files) |file| {
        if (file.status == .deleted) continue;
        const head_language = ts_runtime.languageForPath(file.path) orelse continue;
        const base_path = basePathOf(file);
        if (blobs.reasonFor(base_path) == .too_large) continue;
        const head_source = try readHeadSource(
            scratch_allocator,
            io,
            options.checkout_root,
            file.path,
        ) orelse continue;
        if (head_source.len > max_file_bytes) continue;
        const head_records = try extractFunctionsAlloc(
            scratch_allocator,
            head_language,
            head_source,
        );
        const base_source = baseSourceFor(&blobs, file, base_path) orelse "";
        const base_language = ts_runtime.languageForPath(base_path) orelse head_language;
        const base_records = if (base_source.len > 0)
            try extractFunctionsAlloc(scratch_allocator, base_language, base_source)
        else
            &[_]FunctionRecord{};
        const deltas = try diffFunctionsAlloc(
            allocator,
            base_records,
            head_records,
            changedLinesFor(changed, file.path),
        );
        errdefer freeDeltas(allocator, deltas);
        try result.append(allocator, .{ .path = file.path, .functions = deltas });
    }
    return result.toOwnedSlice(allocator);
}

pub fn freeFileFunctions(allocator: std.mem.Allocator, files: []const FileFunctions) void {
    std.debug.assert(files.len <= max_batch_files);
    for (files) |file| freeDeltas(allocator, file.functions);
    if (files.len > 0) allocator.free(files);
}

fn freeFunctionDeltaSlices(allocator: std.mem.Allocator, files: []const FileFunctions) void {
    std.debug.assert(files.len <= max_batch_files);
    for (files) |file| freeDeltas(allocator, file.functions);
}

fn basePathOf(file: FileInput) []const u8 {
    std.debug.assert(file.path.len > 0);
    if (file.basePath.len > 0) return file.basePath;
    return file.path;
}

fn baseSourceFor(blobs: *const BaseBlobs, file: FileInput, base_path: []const u8) ?[]const u8 {
    std.debug.assert(base_path.len <= max_file_bytes);
    if (file.status == .added) return null;
    if (base_path.len == 0) return null;
    return blobs.contentFor(base_path);
}

fn basePathsAlloc(
    allocator: std.mem.Allocator,
    files: []const FileInput,
) ![]const []const u8 {
    std.debug.assert(files.len <= max_batch_files);
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(allocator);
    for (files) |file| {
        if (file.status == .added) continue;
        if (file.status == .deleted) continue;
        const base_path = basePathOf(file);
        if (base_path.len == 0) continue;
        if (ts_runtime.languageForPath(base_path) == null) continue;
        if (containsPath(paths.items, base_path)) continue;
        if (paths.items.len >= max_batch_files) break;
        try paths.append(allocator, base_path);
    }
    std.debug.assert(paths.items.len <= max_batch_files);
    return paths.toOwnedSlice(allocator);
}

fn containsPath(paths: []const []const u8, path: []const u8) bool {
    std.debug.assert(path.len > 0);
    for (paths) |candidate| {
        if (std.mem.eql(u8, candidate, path)) return true;
    }
    return false;
}

fn changedLinesFor(files: []const FileChangedLines, path: []const u8) []const u32 {
    std.debug.assert(path.len > 0);
    for (files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.lines;
    }
    return &.{};
}

fn readHeadSource(
    allocator: std.mem.Allocator,
    io: std.Io,
    checkout_root: []const u8,
    path: []const u8,
) !?[]const u8 {
    std.debug.assert(checkout_root.len > 0);
    std.debug.assert(path.len > 0);
    const joined = try std.fs.path.join(allocator, &.{ checkout_root, path });
    defer allocator.free(joined);
    return std.Io.Dir.cwd().readFileAlloc(
        io,
        joined,
        allocator,
        .limited(max_file_bytes + 1),
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
}

comptime {
    std.debug.assert(max_file_bytes > 0);
    std.debug.assert(max_file_bytes <= std.math.maxInt(u32));
    std.debug.assert(max_functions > 0);
    std.debug.assert(max_ast_nodes > 0);
    std.debug.assert(max_ast_depth > 0);
    std.debug.assert(max_measure_stack > 0);
    std.debug.assert(max_batch_files > 0);
    std.debug.assert(max_batch_stdin_bytes > 0);
    std.debug.assert(review_schema.max_records > 0);
    std.debug.assert(review_schema.max_string_bytes > 0);
    std.debug.assert(@backingInt(review_git.FileStatus.added) == 0);
}
