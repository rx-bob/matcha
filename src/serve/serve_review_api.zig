const std = @import("std");
const catalog = @import("serve_catalog.zig");
const routes = @import("serve_routes.zig");
const lsp = @import("../lsp/lsp_manager.zig");
const registry = @import("../lsp/lsp_registry.zig");
const review_pr = @import("../review/review_pr.zig");
const discuss = @import("../review/review_discuss.zig");

pub const prefix = "/api/review/";

pub const DiscussionServices = struct {
    cache: ?*BackendCache = null,
    cancel_socket: ?std.posix.fd_t = null,
    discover: *const fn (std.mem.Allocator, std.Io) anyerror!discuss.BackendCatalog = discuss.discoverBackends,
    checkout_issue: *const fn (std.mem.Allocator, std.Io, Checkout, bool) anyerror!?[]const u8 = checkoutIssue,
    run_turn: *const fn (std.mem.Allocator, std.Io, []const u8, discuss.DiscussRequest, ?[]const u8, u64, ?std.posix.fd_t) anyerror!discuss.DiscussResult = discuss.runDiscussionTurn,
};

pub const BackendCache = struct {
    lock: std.Io.Mutex = .init,
    entries: ?discuss.BackendCatalog = null,
    expiry: std.Io.Timestamp = .zero,

    pub fn deinit(self: *BackendCache, allocator: std.mem.Allocator) void {
        if (self.entries) |*entries| discuss.freeCatalog(allocator, entries);
    }
};
pub const max_source_file_bytes = 2 * 1024 * 1024;

pub const Response = struct {
    status: []const u8,
    body: []const u8,

    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

const Query = struct {
    artifact: ?[]const u8 = null,
    path: ?[]const u8 = null,
    line: ?[]const u8 = null,
    col: ?[]const u8 = null,
    token: ?[]const u8 = null,
    warm: ?[]const u8 = null,
};

fn parseQuery(allocator: std.mem.Allocator, args: []const u8) !Query {
    var query: Query = .{};
    var parameters = std.mem.splitScalar(u8, args, '&');
    while (parameters.next()) |parameter| {
        const eq = std.mem.indexOfScalar(u8, parameter, '=') orelse return error.InvalidQuery;
        const name = parameter[0..eq];
        const value = parameter[eq + 1 ..];
        const slot = inline for (@typeInfo(Query).@"struct".field_names) |name_key| {
            if (std.mem.eql(u8, name, name_key)) break &@field(query, name_key);
        } else return error.InvalidQuery;
        if (slot.* != null or value.len == 0) return error.InvalidQuery;
        const form_value = try allocator.dupe(u8, value);
        defer allocator.free(form_value);
        for (form_value) |*byte| if (byte.* == '+') {
            byte.* = ' ';
        };
        slot.* = try routes.percentDecode(allocator, form_value);
    }
    return query;
}

pub const Checkout = struct {
    root: []const u8,
    language: ?[]const u8,
    head_sha: ?[]const u8,
    base_sha: ?[]const u8 = null,
};

fn lookup(allocator: std.mem.Allocator, scanner: *catalog.Scanner, artifact: []const u8) !?Checkout {
    var guard = scanner.snapshotLock();
    defer guard.release();
    const snapshot = guard.get() orelse return null;
    const entry = snapshot.findEntry(artifact) orelse return null;
    if (!std.mem.eql(u8, @tagName(entry.kind), "review")) return null;
    const root = entry.metadata.checkout_root orelse return null;
    if (!std.fs.path.isAbsolute(root) or std.mem.indexOfScalar(u8, root, 0) != null) return null;
    const root_owned = try allocator.dupe(u8, root);
    errdefer allocator.free(root_owned);
    const language = entry.metadata.review_language;
    const owned_language = if (language) |value| try allocator.dupe(u8, value) else null;
    errdefer if (owned_language) |value| allocator.free(value);
    const head_sha = if (entry.metadata.review_head_sha) |sha| try allocator.dupe(u8, sha) else null;
    errdefer if (head_sha) |value| allocator.free(value);
    const base_sha = if (entry.metadata.review_base_sha) |sha| try allocator.dupe(u8, sha) else null;
    return .{ .root = root_owned, .language = owned_language, .head_sha = head_sha, .base_sha = base_sha };
}

pub fn revisionMessage(expected: []const u8, porcelain: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    const oid = "# branch.oid ";
    const first = lines.next() orelse return "Could not verify the source revision";
    if (!std.mem.startsWith(u8, first, oid)) return "Could not verify the source revision";
    if (!std.ascii.eqlIgnoreCase(first[oid.len..], expected)) return "The checkout HEAD differs from the reviewed commit";
    while (lines.next()) |line| {
        if (line.len > 0 and line[0] != '#') return if (line[0] == '?') "Untracked files are present in the review checkout" else "Tracked files have changed since the reviewed commit";
    }
    return null;
}

fn checkoutIssue(allocator: std.mem.Allocator, io: std.Io, checkout: Checkout, include_untracked: bool) !?[]const u8 {
    const sha = checkout.head_sha orelse return null;
    if (!review_pr.validSha(sha)) return "The review does not record a full commit ID";
    const dir = std.Io.Dir.openDirAbsolute(io, checkout.root, .{ .follow_symlinks = false }) catch return "The review checkout is unavailable";
    defer dir.close(io);
    const git_entry = dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch return "The review checkout is not a Git worktree";
    if (git_entry.kind != .directory and git_entry.kind != .file) return "The review checkout is not a Git worktree";
    const run = std.process.run(allocator, io, .{
        .argv = &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "status", "--porcelain=v2", "--branch", if (include_untracked) "--untracked-files=normal" else "--untracked-files=no" },
        .cwd = .{ .path = checkout.root },
        .stdout_limit = .limited(128 * 1024),
        .stderr_limit = .limited(4 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return "Could not verify the source revision",
    };
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    if (!run.term.success()) return "Could not verify the source revision";
    return revisionMessage(sha, run.stdout);
}

pub fn languageForPath(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    const extensions = .{
        .{ ".java", "java" }, .{ ".rb", "ruby" },       .{ ".zig", "zig" },        .{ ".ts", "typescript" },
        .{ ".tsx", "tsx" },   .{ ".js", "javascript" }, .{ ".jsx", "jsx" },        .{ ".svelte", "svelte" },
        .{ ".json", "json" }, .{ ".md", "markdown" },   .{ ".html", "html" },      .{ ".css", "css" },
        .{ ".xml", "xml" },   .{ ".py", "python" },     .{ ".sh", "shellscript" }, .{ ".yml", "yaml" },
        .{ ".yaml", "yaml" }, .{ ".go", "go" },         .{ ".rs", "rust" },        .{ ".sql", "sql" },
        .{ ".kt", "kotlin" }, .{ ".c", "c" },           .{ ".cpp", "cpp" },
    };
    inline for (extensions) |entry| if (std.ascii.eqlIgnoreCase(extension, entry[0])) return entry[1];
    return "text";
}

pub const Source = struct {
    path: []const u8,
    language: []const u8,
    content: []const u8,
    lineCount: usize,
    truncated: bool,

    pub fn deinit(self: Source, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

pub fn readSource(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) !Source {
    const file = try routes.openRelativeRegularFile(allocator, io, root, path);
    defer file.close(io);

    const buffer = try allocator.alloc(u8, max_source_file_bytes + 1);
    errdefer allocator.free(buffer);
    const count = try file.readPositionalAll(io, buffer, 0);
    const truncated = count > max_source_file_bytes;
    var text = buffer[0..@min(count, max_source_file_bytes)];
    if (truncated) {
        var tail = text.len - 1;
        while (tail > text.len - 4 and (text[tail] & 0xc0) == 0x80) tail -= 1;
        const length = std.unicode.utf8ByteSequenceLength(text[tail]) catch return error.BinaryFile;
        if (tail + length > text.len) text = text[0..tail];
    }
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.BinaryFile;
    const line_count = lineCount(text);
    const content = try allocator.realloc(buffer, text.len);
    return .{ .path = path, .language = languageForPath(path), .content = content, .lineCount = line_count, .truncated = truncated };
}

fn jsonResponse(allocator: std.mem.Allocator, status: []const u8, value: anytype) !Response {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(allocator, value, .{}) };
}

fn failure(allocator: std.mem.Allocator, status: []const u8, message: []const u8) !Response {
    return jsonResponse(allocator, status, .{ .message = message });
}

pub fn handle(allocator: std.mem.Allocator, io: std.Io, scanner: *catalog.Scanner, manager: ?*lsp.Manager, method: []const u8, target: []const u8, body: []const u8) !Response {
    return handleWithDiscussion(allocator, io, scanner, manager, method, target, body, .{});
}

pub fn handleWithDiscussion(
    allocator: std.mem.Allocator,
    io: std.Io,
    scanner: *catalog.Scanner,
    manager: ?*lsp.Manager,
    method: []const u8,
    target: []const u8,
    body: []const u8,
    services: DiscussionServices,
) !Response {
    if (!std.mem.startsWith(u8, target, prefix)) return failure(allocator, "404 Not Found", "Unknown review endpoint");
    const separator = std.mem.indexOfScalar(u8, target, '?') orelse return failure(allocator, "400 Bad Request", "Missing query");
    if (separator < prefix.len) return failure(allocator, "400 Bad Request", "Invalid endpoint");
    const endpoint = target[prefix.len..separator];
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const query = parseQuery(scratch, target[separator + 1 ..]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return failure(allocator, "400 Bad Request", "Invalid query"),
    };
    const artifact = query.artifact orelse return failure(allocator, "400 Bad Request", "Missing artifact");
    routes.validateRelativePath(artifact) catch return failure(allocator, "400 Bad Request", "Invalid artifact path");
    const checkout = try lookup(scratch, scanner, artifact) orelse return failure(allocator, "404 Not Found", "Review not found");
    const is_discuss = std.mem.eql(u8, endpoint, "discuss");
    const is_catalog = std.mem.eql(u8, endpoint, "backends");
    if (std.mem.eql(u8, method, "POST") and !is_discuss) return failure(allocator, "405 Method Not Allowed", "This review endpoint does not accept POST");
    if (is_discuss and !std.mem.eql(u8, method, "POST")) return failure(allocator, "405 Method Not Allowed", "Use POST for review discussion");
    if (is_discuss or is_catalog) {
        if (query.path != null or query.line != null or query.col != null or query.token != null or query.warm != null) {
            return failure(allocator, "400 Bad Request", "Invalid discussion query");
        }
        if (is_catalog) return backendCatalogResponse(allocator, io, services);
        return discussFinding(allocator, scratch, io, checkout, body, services);
    }

    if (std.mem.eql(u8, endpoint, "status")) {
        if (query.token != null or query.line != null or query.col != null) return failure(allocator, "400 Bad Request", "Invalid status query");
        const warm = if (query.warm) |value| std.mem.eql(u8, value, "1") else false;
        if (query.warm != null and !warm) return failure(allocator, "400 Bad Request", "Invalid warm value");
        const opened = std.Io.Dir.openDirAbsolute(io, checkout.root, .{ .follow_symlinks = false }) catch null;
        if (opened) |directory| directory.close(io);
        var status: lsp.Status = .{ .state = if (opened == null) .unavailable else .idle };
        const issue = if (opened != null) try checkoutIssue(scratch, io, checkout, false) else null;
        if (issue) |message| status = .{ .state = .unavailable, .message = message };
        if (opened != null and issue == null) {
            const language = if (query.path) |path| blk: {
                routes.validateRelativePath(path) catch return failure(allocator, "400 Bad Request", "Invalid source path");
                break :blk if (registry.forPath(path)) |spec| spec.language else null;
            } else if (checkout.language) |language| std.meta.stringToEnum(registry.Language, language) else if (registry.forRoot(io, checkout.root)) |spec| spec.language else null;
            status.language = language;
            if (language) |lang| {
                if (manager) |sessions| status = try sessions.status(checkout.root, checkout.head_sha orelse "", lang, warm);
            } else {
                status.state = .unavailable;
                status.message = "No supported language server for this review";
            }
        }
        return jsonResponse(allocator, "200 OK", .{ .available = opened != null and issue == null, .checkoutExists = opened != null, .lsp = status });
    }

    const operation = std.meta.stringToEnum(lsp.Operation, endpoint);
    const is_file = std.mem.eql(u8, endpoint, "file");
    if (operation != null or is_file) {
        if (query.warm != null or (is_file and (query.line != null or query.col != null))) return failure(allocator, "400 Bad Request", "Invalid source query");
        if ((query.token == null) == (query.path == null)) return failure(allocator, "400 Bad Request", "Supply one source path or token");
        if (try checkoutIssue(scratch, io, checkout, false)) |issue| {
            if (is_file) return failure(allocator, "409 Conflict", issue);
            return jsonResponse(allocator, "200 OK", .{ .state = "unavailable", .message = issue });
        }
        const external = if (query.token) |token| blk: {
            const sessions = manager orelse return failure(allocator, "404 Not Found", "Unknown source token");
            break :blk try sessions.external(scratch, checkout.root, checkout.head_sha orelse "", token) orelse return failure(allocator, "404 Not Found", "Unknown source token");
        } else null;
        const source = readRequestedSource(scratch, io, checkout.root, query.path, external) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.BinaryFile => return failure(allocator, "415 Unsupported Media Type", "Source must be UTF-8 text"),
            error.MalformedEncoding, error.NulByte, error.AbsolutePath, error.ParentTraversal, error.PlatformSeparator, error.EmptySegment => return failure(allocator, "400 Bad Request", "Invalid source path"),
            else => return failure(allocator, "404 Not Found", "Source not found"),
        };
        if (is_file) return jsonResponse(allocator, "200 OK", source);
        const line = parsePosition(query.line) orelse return failure(allocator, "400 Bad Request", "Invalid source line");
        const col = parsePosition(query.col) orelse return failure(allocator, "400 Bad Request", "Invalid source column");
        if (!validPosition(source.content, line, col)) return failure(allocator, "400 Bad Request", "Source position is out of range");
        const spec = registry.forPath(source.path) orelse return jsonResponse(allocator, "200 OK", .{ .state = "unavailable", .message = "No supported language server for this file" });
        const sessions = manager orelse return jsonResponse(allocator, "200 OK", .{ .state = "unavailable", .message = "Language server is unavailable" });
        const navigation_body = try sessions.navigate(allocator, checkout.root, checkout.head_sha orelse "", spec.language, .{
            .operation = operation.?,
            .path = source.path,
            .content = source.content,
            .uri = if (external) |value| value.uri else null,
            .position = .{ .line = line, .character = col },
        });
        return .{ .status = "200 OK", .body = navigation_body };
    }
    return failure(allocator, "404 Not Found", "Unknown review endpoint");
}

fn backendCatalogResponse(allocator: std.mem.Allocator, io: std.Io, services: DiscussionServices) !Response {
    const cache = services.cache orelse {
        var entries = try services.discover(allocator, io);
        defer discuss.freeCatalog(allocator, &entries);
        return jsonResponse(allocator, "200 OK", .{ .backends = entries });
    };
    try cache.lock.lock(io);
    defer cache.lock.unlock(io);
    const now = std.Io.Clock.awake.now(io);
    if (cache.entries == null or now.nanoseconds >= cache.expiry.nanoseconds) {
        const entries = try services.discover(allocator, io);
        if (cache.entries) |*previous| discuss.freeCatalog(allocator, previous);
        cache.entries = entries;
        cache.expiry = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(60));
    }
    return jsonResponse(allocator, "200 OK", .{ .backends = cache.entries.? });
}

fn discussFinding(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    checkout: Checkout,
    body: []const u8,
    services: DiscussionServices,
) !Response {
    const parsed = std.json.parseFromSliceLeaky(discuss.DiscussRequest, scratch, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return failure(allocator, "400 Bad Request", "Invalid discussion request"),
    };
    if (!validDiscussion(parsed)) return failure(allocator, "400 Bad Request", "Invalid finding, model, conversation or source anchor");
    if (checkout.head_sha == null) return failure(allocator, "409 Conflict", "The review does not record a full commit ID");
    if (try services.checkout_issue(scratch, io, checkout, true)) |issue| return failure(allocator, "409 Conflict", issue);
    const canonical_root = std.Io.Dir.realPathFileAbsoluteAlloc(io, checkout.root, scratch) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return failure(allocator, "409 Conflict", "The review checkout is unavailable"),
    };

    const excerpt = if (parsed.anchor) |anchor| try anchorExcerpt(scratch, io, canonical_root, checkout.base_sha, anchor) else null;
    const result = services.run_turn(allocator, io, canonical_root, parsed, excerpt, discuss.turn_timeout_ns, services.cancel_socket) catch |err| switch (err) {
        error.OutOfMemory, error.ClientDisconnected => return err,
        error.Timeout => return failure(allocator, "504 Gateway Timeout", "The discussion backend timed out. Try again or copy the prompt."),
        error.BackendNotInstalled => return failure(allocator, "502 Bad Gateway", "The selected discussion backend is unavailable."),
        error.PromptTooLarge => return failure(allocator, "400 Bad Request", "The conversation exceeds the selected backend's prompt limit."),
        else => return failure(allocator, "502 Bad Gateway", "The discussion backend failed. Check the backend login and model, or copy the prompt."),
    };
    defer result.deinit(allocator);
    return jsonResponse(allocator, "200 OK", result);
}

fn validDiscussion(request: discuss.DiscussRequest) bool {
    if (!discuss.validModel(request.model)) return false;
    if (!nonblank(request.title) or !nonblank(request.reason) or request.messages.len == 0 or request.messages.len > 128) return false;
    if (request.messages[request.messages.len - 1].role != .user) return false;
    for (request.messages) |message| {
        if (!nonblank(message.text)) return false;
    }
    if (request.anchor) |anchor| {
        routes.validateRelativePath(anchor.file) catch return false;
        if (anchor.side != .file and (anchor.startLine == 0 or anchor.endLine < anchor.startLine)) return false;
    }
    return true;
}

fn nonblank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \r\n\t").len > 0;
}

fn anchorExcerpt(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    base_sha: ?[]const u8,
    anchor: discuss.Anchor,
) !?[]const u8 {
    if (anchor.side == .old) {
        const base = base_sha orelse return null;
        if (!review_pr.validSha(base)) return null;
        const object = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ base, anchor.file });
        defer allocator.free(object);
        const read = std.process.run(allocator, io, .{
            .argv = &.{ "git", "--no-replace-objects", "cat-file", "blob", object },
            .cwd = .{ .path = root },
            .stdout_limit = .limited(max_source_file_bytes),
            .stderr_limit = .limited(4096),
            .timeout = (std.Io.Timeout{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } }).toDeadline(io),
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        defer allocator.free(read.stdout);
        defer allocator.free(read.stderr);
        if (!read.term.success()) return null;
        if (std.mem.indexOfScalar(u8, read.stdout, 0) != null or !std.unicode.utf8ValidateSlice(read.stdout)) return null;
        return excerptLines(allocator, read.stdout, anchor);
    }

    const source = readSource(allocator, io, root, anchor.file) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer source.deinit(allocator);
    return excerptLines(allocator, source.content, anchor);
}

fn excerptLines(allocator: std.mem.Allocator, content: []const u8, anchor: discuss.Anchor) !?[]const u8 {
    const line_count = lineCount(content);
    if (line_count == 0 or anchor.startLine > line_count) return null;
    const start = @max(1, anchor.startLine -| 25);
    const end = @min(anchor.endLine +| 25, start + 100, line_count);
    var first: ?usize = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var number: u32 = 1;
    var length: usize = 0;
    while (lines.next()) |line| : (number += 1) {
        if (number < start) continue;
        if (number > end) break;
        if (first == null) first = @intFromPtr(line.ptr) - @intFromPtr(content.ptr);
        length = @intFromPtr(line.ptr) - @intFromPtr(content.ptr) + line.len - first.?;
    }
    const offset = first orelse return null;
    var bounded = @min(length, 16 * 1024);
    while (bounded < length and (content[offset + bounded] & 0xc0) == 0x80) bounded -= 1;
    return try allocator.dupe(u8, content[offset .. offset + bounded]);
}

fn readRequestedSource(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: ?[]const u8, external: ?lsp.External) !Source {
    if (external) |value| {
        if (value.content) |content| {
            if (std.mem.indexOfScalar(u8, content, 0) != null or !std.unicode.utf8ValidateSlice(content)) return error.BinaryFile;
            return .{ .path = value.path, .language = languageForPath(value.path), .content = content, .lineCount = lineCount(content), .truncated = false };
        }
        return readSource(allocator, io, value.base orelse return error.FileNotFound, value.path);
    }
    return readSource(allocator, io, root, path.?);
}

fn lineCount(text: []const u8) usize {
    return if (text.len == 0) 0 else std.mem.count(u8, text, "\n") + @as(usize, @intFromBool(text[text.len - 1] != '\n'));
}

fn parsePosition(input: ?[]const u8) ?u32 {
    const raw = input orelse return null;
    for (raw) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseUnsigned(u32, raw, 10) catch return null;
    return if (value > 0) value - 1 else null;
}

fn validPosition(content: []const u8, line_number: u32, column: u32) bool {
    var lines = std.mem.splitScalar(u8, content, '\n');
    for (0..line_number) |_| _ = lines.next() orelse return false;
    const line = std.mem.trimEnd(u8, lines.next() orelse return false, "\r");
    if (column > line.len) return false;
    var chars = (std.unicode.Utf8View.init(line) catch return false).iterator();
    var offset: u32 = 0;
    while (offset < column) {
        const point = chars.nextCodepoint() orelse return false;
        offset += if (point > 0xffff) @as(u32, 2) else 1;
    }
    return offset == column;
}

pub fn writeResponse(writer: *std.Io.Writer, response: Response, head: bool) !void {
    try writer.print("HTTP/1.1 {s}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n", .{ response.status, response.body.len });
    if (!head) try writer.writeAll(response.body);
}
