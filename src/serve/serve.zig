const std = @import("std");

pub const assets = @import("../render/assets.zig");
pub const serve_options = @import("serve_options.zig");
pub const serve_catalog = @import("serve_catalog.zig");
const serve_routes = @import("serve_routes.zig");

pub const net = std.Io.net;

var listen_fd: std.atomic.Value(std.posix.fd_t) = .init(-1);

extern "c" fn close(fd: std.posix.fd_t) c_int;

fn signalHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    const fd = listen_fd.load(.acquire);
    std.debug.assert(fd >= -1);
    if (fd != -1) {
        _ = close(fd);
        listen_fd.store(-1, .release);
    }
}

fn setListenFd(fd: std.posix.fd_t) void {
    std.debug.assert(fd >= -1);
    listen_fd.store(fd, .release);
}

fn resetListenFd() void {
    const fd = listen_fd.swap(-1, .acq_rel);
    std.debug.assert(listen_fd.load(.acquire) == -1);
    if (fd != -1) {
        _ = close(fd);
    }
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

    setListenFd(server.socket.handle);
    installShutdownHandler();

    const bound_port = server.socket.address.getPort();
    std.debug.assert(options.port == 0 or bound_port == options.port);
    try writeStartupReport(stdout, options, bound_port, &scanner);
    try stdout.flush();

    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.SocketNotListening => {
                resetListenFd();
                return .ok;
            },
            error.ConnectionAborted => continue,
            else => {
                if (listen_fd.load(.acquire) == -1) return .ok;
                return err;
            },
        };
        handleConnection(allocator, io, stream, &scanner) catch {};
        stream.close(io);
    }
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
    std.debug.assert(scanner.root.len > 0);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);
    const reader: *std.Io.Reader = &stream_reader.interface;
    const writer: *std.Io.Writer = &stream_writer.interface;

    const request_line = try readRequestLine(reader, writer) orelse return;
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

    try drainRequestHeaders(reader, writer);
    try dispatchRequest(allocator, io, writer, scanner, method, path);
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

fn drainRequestHeaders(reader: *std.Io.Reader, writer: *std.Io.Writer) !void {
    while (true) {
        const header = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try writeStatus(
                    writer,
                    .bad_request,
                    "text/plain; charset=utf-8",
                    "headers too large",
                );
                try writer.flush();
                return;
            },
            else => return err,
        } orelse return;
        const header_trimmed = std.mem.trim(u8, header, " \t\r");
        std.debug.assert(header_trimmed.len <= header.len);
        if (header_trimmed.len == 0) return;
    }
}

fn dispatchRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    scanner: *serve_catalog.Scanner,
    method: []const u8,
    path: []const u8,
) !void {
    std.debug.assert(method.len > 0);
    std.debug.assert(path.len > 0);
    if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
        try writeStatus(
            writer,
            .method_not_allowed,
            "text/plain; charset=utf-8",
            "method not allowed",
        );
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

    fn reason(self: StatusCode) []const u8 {
        return switch (self) {
            .ok => "200 OK",
            .not_found => "404 Not Found",
            .method_not_allowed => "405 Method Not Allowed",
            .bad_request => "400 Bad Request",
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
