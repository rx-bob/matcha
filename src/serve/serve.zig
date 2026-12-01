const std = @import("std");

pub const assets = @import("../render/assets.zig");
pub const serve_options = @import("serve_options.zig");
pub const serve_catalog = @import("serve_catalog.zig");
const nav_store = @import("../nav/nav_store.zig");
const serve_review_api = @import("serve_review_api.zig");
const serve_routes = @import("serve_routes.zig");

pub const net = std.Io.net;

pub const max_post_body_bytes: usize = 256 * 1024;

var shutdown_requested: std.atomic.Value(bool) = .init(false);

fn signalHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    shutdown_requested.store(true, .release);
}

fn installShutdownHandler() void {
    std.debug.assert(@sizeOf(std.posix.Sigaction) > 0);
    const handler: std.posix.Sigaction = .{
        .handler = .{ .handler = signalHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &handler, null);
    std.posix.sigaction(std.posix.SIG.TERM, &handler, null);
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: serve_options.ServeOptions,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !serve_options.ExitCode {
    std.debug.assert(options.host.len > 0);
    std.debug.assert(options.interval_seconds > 0);
    std.debug.assert(options.directory.len > 0);
    const address = resolveAddress(options.host, options.port) catch |err| {
        try stderr.print("matcha serve: cannot resolve {s}: {s}\n", .{
            options.host,
            @errorName(err),
        });
        return .failure;
    };

    var server = net.IpAddress.listen(&address, io, .{ .reuse_address = true }) catch |err| {
        try stderr.print("matcha serve: cannot bind {s}:{d}: {s}\n", .{
            options.host,
            options.port,
            @errorName(err),
        });
        return .failure;
    };
    defer server.deinit(io);

    var scanner = serve_catalog.Scanner.init(
        io,
        options.directory,
        options.interval_seconds,
        serve_catalog.scan,
    );
    scanner.enableDiagnostics(stderr);
    scanner.initialScan(allocator);
    defer scanner.stop(allocator);

    try scanner.start(allocator);

    var store_storage: ?nav_store.Store = if (options.nav_cache_root) |custom_root|
        try nav_store.Store.init(allocator, io, custom_root)
    else
        nav_store.Store.init(allocator, io, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                try stderr.print("matcha serve: navigation store unavailable: {s}\n", .{@errorName(err)});
                break :blk null;
            },
        };
    defer if (store_storage) |*store| store.deinit();
    const store_ptr: ?*nav_store.Store = if (store_storage) |*store| store else null;

    shutdown_requested.store(false, .release);
    installShutdownHandler();

    const bound_port = server.socket.address.getPort();
    const allow_remote_discussion = !std.mem.eql(u8, options.host, "0.0.0.0");
    std.debug.assert(options.port == 0 or bound_port == options.port);
    if (options.on_listening) |callback| try callback(options.on_listening_context, bound_port);
    try writeStartupReport(stdout, options, bound_port, &scanner);
    try stdout.flush();

    var discussion_cache: serve_review_api.BackendCache = .{};
    defer discussion_cache.deinit(allocator);
    var connections: std.Io.Group = .init;
    defer connections.cancel(io);
    var active_connections: std.atomic.Value(u32) = .init(0);
    const max_connections = 16;
    while (!shutdown_requested.load(.acquire)) {
        var ready: std.c.pollfd = .{ .fd = server.socket.handle, .events = std.c.POLL.IN, .revents = 0 };
        const result = std.c.poll((&ready)[0..1], 1, 250);
        if (result == 0 or (result < 0 and std.posix.errno(result) == .INTR)) continue;
        if (result < 0) return error.ListenPollFailed;
        if (ready.revents & std.c.POLL.IN == 0) return error.ListenSocketClosed;
        const stream = server.accept(io) catch |err| switch (err) {
            error.SocketNotListening => return .ok,
            error.ConnectionAborted => continue,
            else => return err,
        };
        if (active_connections.load(.acquire) >= max_connections) {
            stream.close(io);
            continue;
        }
        _ = active_connections.fetchAdd(1, .acq_rel);
        connections.concurrent(io, handleAcceptedConnection, .{ allocator, io, stream, &scanner, store_ptr, &active_connections, allow_remote_discussion, &discussion_cache }) catch {
            _ = active_connections.fetchSub(1, .acq_rel);
            stream.close(io);
        };
    }
    return .ok;
}

fn handleAcceptedConnection(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    scanner: *serve_catalog.Scanner,
    store: ?*nav_store.Store,
    active_connections: *std.atomic.Value(u32),
    allow_remote_discussion: bool,
    discussion_cache: *serve_review_api.BackendCache,
) void {
    defer _ = active_connections.fetchSub(1, .acq_rel);
    defer stream.close(io);
    handleConnectionWithReviews(allocator, io, stream, scanner, store, allow_remote_discussion, discussion_cache) catch {};
}

pub fn resolveAddress(host: []const u8, port: u16) !net.IpAddress {
    std.debug.assert(host.len > 0);
    if (std.mem.eql(u8, host, "0.0.0.0")) {
        const address: net.IpAddress = .{ .ip4 = net.Ip4Address.unspecified(port) };
        std.debug.assert(address.getPort() == port);
        return address;
    }
    if (std.mem.eql(u8, host, "127.0.0.1")) {
        const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };
        std.debug.assert(address.getPort() == port);
        return address;
    }
    const parsed = try net.IpAddress.parseIp4(host, port);
    std.debug.assert(parsed.getPort() == port);
    return parsed;
}

pub fn writeStartupReport(
    stdout: *std.Io.Writer,
    options: serve_options.ServeOptions,
    bound_port: u16,
    scanner: *serve_catalog.Scanner,
) !void {
    std.debug.assert(bound_port > 0);
    std.debug.assert(scanner.root.len > 0);
    std.debug.assert(options.host.len > 0);
    std.debug.assert(options.interval_seconds > 0);
    var artifact_count: usize = 0;
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        if (guard.get()) |catalog| {
            artifact_count = catalog.entries.len;
        }
    }

    const open_host: []const u8 = if (std.mem.eql(u8, options.host, "0.0.0.0"))
        "127.0.0.1"
    else
        options.host;

    const plural: []const u8 = if (artifact_count == 1) "artifact" else "artifacts";

    try stdout.print(
        "matcha serve: root {s}\n",
        .{options.directory},
    );
    try stdout.print(
        "matcha serve: serving {d} {s} at http://{s}:{d}/\n",
        .{ artifact_count, plural, open_host, bound_port },
    );
    try stdout.print(
        "matcha serve: listening on {s}:{d} (refresh every {d}s)\n",
        .{ options.host, bound_port, options.interval_seconds },
    );
}

pub fn handleConnection(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    scanner: *serve_catalog.Scanner,
) !void {
    return handleConnectionWithReviews(allocator, io, stream, scanner, null, false, null);
}

pub fn handleConnectionWithNav(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    scanner: *serve_catalog.Scanner,
    store: ?*nav_store.Store,
) !void {
    return handleConnectionWithReviews(allocator, io, stream, scanner, store, false, null);
}

fn handleConnectionWithReviews(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: net.Stream,
    scanner: *serve_catalog.Scanner,
    store: ?*nav_store.Store,
    allow_remote_discussion: bool,
    discussion_cache: ?*serve_review_api.BackendCache,
) !void {
    std.debug.assert(scanner.root.len > 0);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);
    const reader: *std.Io.Reader = &stream_reader.interface;
    const writer: *std.Io.Writer = &stream_writer.interface;

    const buffered_line = try readRequestLine(reader, writer) orelse return;
    var line_storage: [4096]u8 = undefined;
    const request_line = line_storage[0..buffered_line.len];
    @memcpy(request_line, buffered_line);
    const trimmed = std.mem.trim(u8, request_line, " \t\r");
    const method_end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse {
        try writeStatus(
            writer,
            .bad_request,
            "text/plain; charset=utf-8",
            "malformed request line",
        );
        try writer.flush();
        return;
    };
    const method = trimmed[0..method_end];
    std.debug.assert(method_end <= trimmed.len);
    const rest = trimmed[method_end + 1 ..];
    std.debug.assert(method_end + 1 <= trimmed.len);
    const path_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    const path = rest[0..path_end];
    if (method.len == 0 or path.len == 0) {
        try writeStatus(writer, .bad_request, "text/plain; charset=utf-8", "malformed request line");
        try writer.flush();
        return;
    }

    const review = std.mem.startsWith(u8, path, serve_review_api.prefix);
    const post = review and std.mem.eql(u8, method, "POST");
    const target = path[0 .. std.mem.indexOfScalar(u8, path, '?') orelse path.len];
    const catalog = std.mem.eql(u8, target, serve_review_api.prefix ++ "backends");
    const headers = drainRequestHeaders(reader) catch |err| switch (err) {
        error.StreamTooLong, error.InvalidHeaders => {
            try writeRequestError(writer, review, .bad_request, "Invalid request headers");
            try writer.flush();
            return;
        },
        else => return err,
    };
    const body_length = if (post) headers.content_length orelse 0 else 0;
    if (body_length > max_post_body_bytes) {
        try writeRequestError(writer, review, .content_too_large, "Request body too large");
        try writer.flush();
        return;
    }
    if (post and (headers.content_length == null or !headers.is_json)) {
        try writeRequestError(writer, review, .bad_request, "Expected a JSON request body with Content-Length");
        try writer.flush();
        return;
    }
    if ((post or catalog) and !allowedDiscussionOrigin(stream, &headers, allow_remote_discussion)) {
        try writeRequestError(writer, true, .forbidden, "Open the review using the matcha serve IP address or localhost");
        try writer.flush();
        return;
    }
    std.debug.assert(body_length <= max_post_body_bytes);
    const body = try allocator.alloc(u8, body_length);
    defer allocator.free(body);
    reader.readSliceAll(body) catch |err| switch (err) {
        error.EndOfStream => {
            try writeRequestError(writer, review, .bad_request, "Incomplete request body");
            try writer.flush();
            return;
        },
        else => return err,
    };
    try dispatchRequest(allocator, io, writer, scanner, store, method, path, body, .{
        .cache = discussion_cache,
        .cancel_socket = if (headers.origin_len != null) stream.socket.handle else null,
    });
    try writer.flush();
}

fn readRequestLine(reader: *std.Io.Reader, writer: *std.Io.Writer) !?[]const u8 {
    const line = reader.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => {
            try writeStatus(
                writer,
                .bad_request,
                "text/plain; charset=utf-8",
                "request line too long",
            );
            try writer.flush();
            return null;
        },
        else => return err,
    };
    if (line) |value| std.debug.assert(value.len <= std.math.maxInt(u32));
    return line;
}

const RequestHeaders = struct {
    content_length: ?usize = null,
    is_json: bool = false,
    host: [256]u8 = undefined,
    host_len: ?usize = null,
    origin: [256]u8 = undefined,
    origin_len: ?usize = null,
};

fn drainRequestHeaders(reader: *std.Io.Reader) !RequestHeaders {
    var headers: RequestHeaders = .{};
    var saw_content_type = false;
    for (0..129) |index| {
        const raw = try reader.takeDelimiter('\n') orelse return error.InvalidHeaders;
        const header = std.mem.trimEnd(u8, raw, "\r");
        if (header.len == 0) return headers;
        if (index == 128) return error.InvalidHeaders;
        const separator = std.mem.indexOfScalar(u8, header, ':') orelse return error.InvalidHeaders;
        const name = header[0..separator];
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null) return error.InvalidHeaders;
        const value = std.mem.trim(u8, header[separator + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return error.InvalidHeaders;
        if (std.ascii.eqlIgnoreCase(name, "Host")) {
            if (headers.host_len != null or value.len > headers.host.len) return error.InvalidHeaders;
            @memcpy(headers.host[0..value.len], value);
            headers.host_len = value.len;
        }
        if (std.ascii.eqlIgnoreCase(name, "Origin")) {
            if (headers.origin_len != null or value.len > headers.origin.len) return error.InvalidHeaders;
            @memcpy(headers.origin[0..value.len], value);
            headers.origin_len = value.len;
        }
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            for (value) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidHeaders;
            const length = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidHeaders;
            if (headers.content_length) |previous| {
                if (previous != length) return error.InvalidHeaders;
            }
            headers.content_length = length;
        }
        if (std.ascii.eqlIgnoreCase(name, "Content-Type")) {
            if (saw_content_type) return error.InvalidHeaders;
            saw_content_type = true;
            const media_end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
            headers.is_json = std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, value[0..media_end], " \t"), "application/json");
        }
    }
    unreachable;
}

fn allowedDiscussionOrigin(stream: net.Stream, headers: *const RequestHeaders, allow_remote: bool) bool {
    const host = headers.host[0 .. headers.host_len orelse return false];
    if (headers.origin_len) |len| {
        const origin = headers.origin[0..len];
        const scheme = "http://";
        if (!std.mem.startsWith(u8, origin, scheme)) return false;
        if (!std.ascii.eqlIgnoreCase(origin[scheme.len..], host)) return false;
    }
    var address: std.c.sockaddr.in = undefined;
    var length: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
    if (std.c.getsockname(stream.socket.handle, @ptrCast(&address), &length) != 0) return false;
    if (length != @sizeOf(std.c.sockaddr.in) or address.family != std.c.AF.INET) return false;
    const local_address: [4]u8 = @bitCast(address.addr);
    if (!allow_remote and local_address[0] != 127) return false;
    if (!allow_remote and (stream.socket.address != .ip4 or stream.socket.address.ip4.bytes[0] != 127)) return false;

    const host_end = std.mem.indexOfScalar(u8, host, ':') orelse host.len;
    const port = if (host_end == host.len) 80 else serve_options.parsePort(host[host_end + 1 ..]) catch return false;
    if (port != std.mem.bigToNative(u16, address.port)) return false;
    const hostname = host[0..host_end];
    if (std.ascii.eqlIgnoreCase(hostname, "localhost")) return local_address[0] == 127;
    const claimed = net.Ip4Address.parse(hostname, port) catch return false;
    return std.mem.eql(u8, &claimed.bytes, &local_address);
}

fn writeRequestError(writer: *std.Io.Writer, review: bool, status: StatusCode, message: []const u8) !void {
    if (!review) return writeStatus(writer, status, "text/plain; charset=utf-8", message);
    var buffer: [256]u8 = undefined;
    var reply: std.Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(.{ .message = message }, .{}, &reply);
    try writeStatus(writer, status, "application/json; charset=utf-8", reply.buffered());
}

fn dispatchRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    scanner: *serve_catalog.Scanner,
    store: ?*nav_store.Store,
    method: []const u8,
    path: []const u8,
    body: []const u8,
    discussion_services: serve_review_api.DiscussionServices,
) !void {
    std.debug.assert(method.len > 0);
    std.debug.assert(path.len > 0);
    const is_review = std.mem.startsWith(u8, path, serve_review_api.prefix);
    const head = std.mem.eql(u8, method, "HEAD");
    const allows_post = is_review and std.mem.eql(u8, method, "POST");
    if (!std.mem.eql(u8, method, "GET") and !head and !allows_post) {
        try writeStatus(
            writer,
            .method_not_allowed,
            "text/plain; charset=utf-8",
            "method not allowed",
        );
        return;
    }
    if (is_review) {
        const response = try serve_review_api.handleWithDiscussion(allocator, io, scanner, store, method, path, body, discussion_services);
        defer response.deinit(allocator);
        try serve_review_api.writeResponse(writer, response, head);
        return;
    }
    if (std.mem.eql(u8, path, "/api/catalog")) {
        try writeCatalogResponse(allocator, writer, scanner);
        return;
    }
    if (std.mem.eql(u8, path, "/favicon.ico")) {
        try writeStatus(writer, .ok, "image/x-icon", "");
        return;
    }
    if (std.mem.startsWith(u8, path, "/artifacts/")) {
        try writeArtifactResponse(allocator, io, writer, scanner, path);
        return;
    }
    if (!std.mem.eql(u8, path, "/")) {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    }
    try writeIndexResponse(writer);
}

fn writeCatalogResponse(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    scanner: *serve_catalog.Scanner,
) !void {
    std.debug.assert(scanner.root.len > 0);
    var guard = scanner.snapshotLock();
    defer guard.release();

    const catalog = guard.get() orelse {
        try writeStatus(
            writer,
            .ok,
            "application/json; charset=utf-8",
            "{\"projects\":[],\"warnings\":[]}",
        );
        return;
    };
    std.debug.assert(catalog.entries.len <= std.math.maxInt(u32));

    const json = serve_catalog.catalogJsonAlloc(allocator, catalog) catch {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "catalog unavailable");
        return;
    };
    defer allocator.free(json);
    std.debug.assert(json.len > 0);

    try writer.print(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n\r\n",
        .{json.len},
    );
    try writer.writeAll(json);
}

const artifact_stream_buffer_len: usize = 8192;

const artifact_extra_headers: []const u8 =
    "X-Content-Type-Options: nosniff\r\n" ++
    "Cache-Control: no-cache, no-store, must-revalidate\r\n";

const OpenArtifact = struct {
    root_dir: std.Io.Dir,
    file: std.Io.File,
    size: u64,
};

fn artifactInCatalog(scanner: *serve_catalog.Scanner, rel_path: []const u8) bool {
    std.debug.assert(rel_path.len > 0);
    std.debug.assert(scanner.root.len > 0);
    var guard = scanner.snapshotLock();
    defer guard.release();
    const catalog = guard.get() orelse return false;
    std.debug.assert(catalog.entries.len <= std.math.maxInt(u32));
    return catalog.findEntry(rel_path) != null;
}

fn openArtifact(io: std.Io, root: []const u8, rel_path: []const u8) ?OpenArtifact {
    std.debug.assert(root.len > 0);
    std.debug.assert(rel_path.len > 0);
    var root_dir = std.Io.Dir.openDirAbsolute(io, root, .{
        .follow_symlinks = false,
    }) catch return null;
    var file = root_dir.openFile(io, rel_path, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
    }) catch {
        root_dir.close(io);
        return null;
    };
    const stat = file.stat(io) catch {
        file.close(io);
        root_dir.close(io);
        return null;
    };
    if (stat.kind != .file) {
        file.close(io);
        root_dir.close(io);
        return null;
    }
    std.debug.assert(stat.kind == .file);
    return .{ .root_dir = root_dir, .file = file, .size = stat.size };
}

fn writeArtifactHeader(writer: *std.Io.Writer, content_length: u64) !void {
    std.debug.assert(artifact_extra_headers.len > 0);
    std.debug.assert(content_length <= std.math.maxInt(u64));
    try writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "{s}" ++
            "Connection: close\r\n\r\n",
        .{ content_length, artifact_extra_headers },
    );
}

fn streamArtifact(io: std.Io, writer: *std.Io.Writer, file: *std.Io.File) !void {
    std.debug.assert(artifact_stream_buffer_len > 0);
    var file_read_buffer: [artifact_stream_buffer_len]u8 = undefined;
    var file_reader = file.readerStreaming(io, &file_read_buffer);
    var read_buffer: [artifact_stream_buffer_len]u8 = undefined;
    const reader: *std.Io.Reader = &file_reader.interface;

    while (true) {
        const got = reader.readSliceShort(&read_buffer) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        std.debug.assert(got <= read_buffer.len);
        if (got == 0) break;
        try writer.writeAll(read_buffer[0..got]);
    }
}

fn writeArtifactResponse(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    scanner: *serve_catalog.Scanner,
    request_path: []const u8,
) !void {
    std.debug.assert(request_path.len > 0);
    std.debug.assert(scanner.root.len > 0);
    const rel_path = serve_routes.parseArtifactRoute(
        allocator,
        request_path,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
            return;
        },
    };
    defer allocator.free(rel_path);
    std.debug.assert(rel_path.len > 0);

    if (!artifactInCatalog(scanner, rel_path)) {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    }

    var opened = openArtifact(io, scanner.root, rel_path) orelse {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    };
    defer opened.root_dir.close(io);
    defer opened.file.close(io);

    try writeArtifactHeader(writer, opened.size);
    try streamArtifact(io, writer, &opened.file);
}

const StatusCode = enum {
    ok,
    not_found,
    method_not_allowed,
    bad_request,
    content_too_large,
    forbidden,

    fn reason(self: StatusCode) []const u8 {
        return switch (self) {
            .ok => "200 OK",
            .not_found => "404 Not Found",
            .method_not_allowed => "405 Method Not Allowed",
            .bad_request => "400 Bad Request",
            .content_too_large => "413 Content Too Large",
            .forbidden => "403 Forbidden",
        };
    }
};

pub fn writeStatus(
    writer: *std.Io.Writer,
    status: StatusCode,
    content_type: []const u8,
    body: []const u8,
) !void {
    std.debug.assert(content_type.len > 0);
    std.debug.assert(body.len <= std.math.maxInt(u32));
    try writer.print(
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status.reason(), content_type, body.len },
    );
    try writer.writeAll(body);
}

pub fn writeIndexResponse(writer: *std.Io.Writer) !void {
    const js = assets.optionalServeJs() orelse {
        try writeStatus(
            writer,
            .not_found,
            "text/plain; charset=utf-8",
            "serve assets unavailable",
        );
        return;
    };
    const css = assets.optionalServeCss() orelse {
        try writeStatus(
            writer,
            .not_found,
            "text/plain; charset=utf-8",
            "serve assets unavailable",
        );
        return;
    };

    const head =
        "<!DOCTYPE html>\n" ++
        "<html lang=\"en\">\n" ++
        "<head>\n" ++
        "<meta charset=\"UTF-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
        "<title>matcha serve</title>\n" ++
        "<style>\n";
    const css_close = "</style>\n";
    const script_open = "</head>\n<body>\n<div id=\"serve-root\"></div>\n<script>\n";
    const script_close = "</script>\n</body>\n</html>\n";
    const tail = "";

    const total = head.len + css.contents.len + css_close.len +
        script_open.len + js.contents.len + script_close.len + tail.len;
    std.debug.assert(css.contents.len <= std.math.maxInt(u32));
    std.debug.assert(js.contents.len <= std.math.maxInt(u32));
    std.debug.assert(total >= head.len);
    std.debug.assert(total >= js.contents.len);
    std.debug.assert(total >= css.contents.len);

    try writer.print(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/html; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Cache-Control: no-cache, no-store, must-revalidate\r\n" ++
            "Connection: close\r\n\r\n",
        .{total},
    );
    try writer.writeAll(head);
    try writer.writeAll(css.contents);
    try writer.writeAll(css_close);
    try writer.writeAll(script_open);
    try writer.writeAll(js.contents);
    try writer.writeAll(script_close);
    try writer.writeAll(tail);
}
