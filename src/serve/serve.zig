const std = @import("std");

const assets = @import("../render/assets.zig");
const serve_options = @import("serve_options.zig");
const serve_catalog = @import("serve_catalog.zig");
const serve_routes = @import("serve_routes.zig");

const net = std.Io.net;

var listen_fd: std.atomic.Value(std.posix.fd_t) = .init(-1);

extern "c" fn close(fd: std.posix.fd_t) c_int;

fn signalHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    const fd = listen_fd.load(.acquire);
    if (fd != -1) {
        _ = close(fd);
        listen_fd.store(-1, .release);
    }
}

fn setListenFd(fd: std.posix.fd_t) void {
    listen_fd.store(fd, .release);
}

fn resetListenFd() void {
    const fd = listen_fd.swap(-1, .acq_rel);
    if (fd != -1) {
        _ = close(fd);
    }
}

fn installShutdownHandler() void {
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
        allocator,
        options.directory,
        options.interval_seconds,
        serve_catalog.scan,
    );
    scanner.enableDiagnostics(stderr);
    scanner.initialScan();
    defer scanner.stop();

    try scanner.start();

    setListenFd(server.socket.handle);
    installShutdownHandler();

    const bound_port = server.socket.address.getPort();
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

fn resolveAddress(host: []const u8, port: u16) !net.IpAddress {
    if (std.mem.eql(u8, host, "0.0.0.0")) {
        return .{ .ip4 = net.Ip4Address.unspecified(port) };
    }
    if (std.mem.eql(u8, host, "127.0.0.1")) {
        return .{ .ip4 = net.Ip4Address.loopback(port) };
    }
    return net.IpAddress.parseIp4(host, port);
}

fn writeStartupReport(
    stdout: *std.Io.Writer,
    options: serve_options.ServeOptions,
    bound_port: u16,
    scanner: *serve_catalog.Scanner,
) !void {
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

pub fn handleConnection(allocator: std.mem.Allocator, io: std.Io, stream: net.Stream, scanner: *serve_catalog.Scanner) !void {
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [8192]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);
    const reader: *std.Io.Reader = &stream_reader.interface;
    const writer: *std.Io.Writer = &stream_writer.interface;

    const request_line = reader.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => {
            try writeStatus(writer, .bad_request, "text/plain; charset=utf-8", "request line too long");
            try writer.flush();
            return;
        },
        else => return err,
    } orelse return;

    const trimmed = std.mem.trim(u8, request_line, " \t\r");
    const method_end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse {
        try writeStatus(writer, .bad_request, "text/plain; charset=utf-8", "malformed request line");
        try writer.flush();
        return;
    };
    const method = trimmed[0..method_end];
    const rest = trimmed[method_end + 1 ..];

    const path_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    const path = rest[0..path_end];

    while (true) {
        const header = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try writeStatus(writer, .bad_request, "text/plain; charset=utf-8", "headers too large");
                try writer.flush();
                return;
            },
            else => return err,
        } orelse break;
        const header_trimmed = std.mem.trim(u8, header, " \t\r");
        if (header_trimmed.len == 0) break;
    }

    if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
        try writeStatus(writer, .method_not_allowed, "text/plain; charset=utf-8", "method not allowed");
        try writer.flush();
        return;
    }

    if (std.mem.eql(u8, path, "/api/catalog")) {
        try writeCatalogResponse(allocator, writer, scanner);
        try writer.flush();
        return;
    }

    if (std.mem.eql(u8, path, "/favicon.ico")) {
        try writeStatus(writer, .ok, "image/x-icon", "");
        try writer.flush();
        return;
    }

    if (std.mem.startsWith(u8, path, "/artifacts/")) {
        try writeArtifactResponse(allocator, io, writer, scanner, path);
        try writer.flush();
        return;
    }

    if (!std.mem.eql(u8, path, "/")) {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        try writer.flush();
        return;
    }

    try writeIndexResponse(writer);
    try writer.flush();
}

fn writeCatalogResponse(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    scanner: *serve_catalog.Scanner,
) !void {
    var guard = scanner.snapshotLock();
    defer guard.release();

    const catalog = guard.get() orelse {
        try writeStatus(writer, .ok, "application/json; charset=utf-8", "{\"projects\":[],\"warnings\":[]}");
        return;
    };

    const json = serve_catalog.catalogJsonAlloc(allocator, catalog) catch {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "catalog unavailable");
        return;
    };
    defer allocator.free(json);

    try writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{json.len},
    );
    try writer.writeAll(json);
}

const artifact_stream_buffer_len: usize = 8192;

const artifact_extra_headers: []const u8 =
    "X-Content-Type-Options: nosniff\r\n" ++
    "Cache-Control: no-cache, no-store, must-revalidate\r\n";

fn writeArtifactResponse(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    scanner: *serve_catalog.Scanner,
    request_path: []const u8,
) !void {
    const rel_path = serve_routes.parseArtifactRoute(allocator, request_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
            return;
        },
    };
    defer allocator.free(rel_path);

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        if (guard.get()) |catalog| {
            if (catalog.findEntry(rel_path) == null) {
                try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
                return;
            }
        } else {
            try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
            return;
        }
    }

    var root_dir = std.Io.Dir.openDirAbsolute(io, scanner.root, .{
        .follow_symlinks = false,
    }) catch {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    };
    defer root_dir.close(io);

    var file = root_dir.openFile(io, rel_path, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
    }) catch {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    };
    defer file.close(io);

    const stat = file.stat(io) catch {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    };
    if (stat.kind != .file) {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "not found");
        return;
    }
    const content_length: u64 = stat.size;

    try writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\n" ++
            "{s}" ++
            "Connection: close\r\n\r\n",
        .{ content_length, artifact_extra_headers },
    );

    var file_read_buffer: [artifact_stream_buffer_len]u8 = undefined;
    var file_reader = file.readerStreaming(io, &file_read_buffer);
    var read_buffer: [artifact_stream_buffer_len]u8 = undefined;
    const reader: *std.Io.Reader = &file_reader.interface;

    while (true) {
        const got = reader.readSliceShort(&read_buffer) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (got == 0) break;
        try writer.writeAll(read_buffer[0..got]);
    }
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

fn writeStatus(
    writer: *std.Io.Writer,
    status: StatusCode,
    content_type: []const u8,
    body: []const u8,
) !void {
    try writer.print(
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status.reason(), content_type, body.len },
    );
    try writer.writeAll(body);
}

fn writeIndexResponse(writer: *std.Io.Writer) !void {
    const js = assets.optionalServeJs() orelse {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "serve assets unavailable");
        return;
    };
    const css = assets.optionalServeCss() orelse {
        try writeStatus(writer, .not_found, "text/plain; charset=utf-8", "serve assets unavailable");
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

    try writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-cache, no-store, must-revalidate\r\nConnection: close\r\n\r\n",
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

const TestScanner = struct {
    tmp: std.testing.TmpDir,
    scanner: serve_catalog.Scanner,
    root: []u8,

    fn deinit(self: *TestScanner) void {
        self.scanner.stop();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn testScanner() !TestScanner {
    const io = std.testing.io;
    const tmp = std.testing.tmpDir(.{});
    const root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    errdefer std.testing.allocator.free(root);
    var scanner = serve_catalog.Scanner.init(
        io,
        std.testing.allocator,
        root,
        5,
        serve_catalog.scan,
    );
    scanner.initialScan();
    return .{ .tmp = tmp, .scanner = scanner, .root = root };
}

test "resolveAddress maps 0.0.0.0 to unspecified" {
    const addr = try resolveAddress("0.0.0.0", 0);
    try std.testing.expect(addr == .ip4);
    try std.testing.expectEqual(@as(u16, 0), addr.ip4.port);
}

test "resolveAddress maps 127.0.0.1 to loopback" {
    const addr = try resolveAddress("127.0.0.1", 0);
    try std.testing.expect(addr == .ip4);
    try std.testing.expectEqual(@as(u16, 0), addr.ip4.port);
}

test "resolveAddress parses explicit ipv4 host" {
    const addr = try resolveAddress("127.0.0.1", 8123);
    try std.testing.expectEqual(@as(u16, 8123), addr.ip4.port);
}

test "writeIndexResponse emits a self-contained HTML shell with embedded assets" {
    var buffer: [65536]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeIndexResponse(&writer);
    const output = buffer[0..writer.end];

    try std.testing.expect(std.mem.startsWith(u8, output, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "Content-Type: text/html; charset=utf-8") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "<!DOCTYPE html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "<title>matcha serve</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "<div id=\"serve-root\"></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "<style>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "<script>") != null);

    const js_asset = assets.serve_js;
    const css_asset = assets.serve_css;
    try std.testing.expect(js_asset.contents.len > 0);
    try std.testing.expect(css_asset.contents.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, output, js_asset.contents) != null);
    try std.testing.expect(std.mem.indexOf(u8, output, css_asset.contents) != null);

    const content_length_header = "Content-Length: ";
    const cl_pos = std.mem.indexOf(u8, output, content_length_header).?;
    const cl_start = cl_pos + content_length_header.len;
    const cl_end = std.mem.indexOfScalarPos(u8, output, cl_start, '\r').?;
    const cl_str = output[cl_start..cl_end];
    const expected_len = std.fmt.parseInt(usize, cl_str, 10) catch unreachable;
    const header_end = std.mem.indexOf(u8, output, "\r\n\r\n").? + 4;
    try std.testing.expectEqual(expected_len, output.len - header_end);
}

test "writeIndexResponse makes no external network requests" {
    var buffer: [65536]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeIndexResponse(&writer);
    const output = buffer[0..writer.end];

    try std.testing.expect(std.mem.indexOf(u8, output, "http://") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "https://") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "src=\"http") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "href=\"http") == null);
}

test "writeStatus emits a complete HTTP response" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeStatus(&writer, .ok, "text/html; charset=utf-8", "hello");
    const output = buffer[0..writer.end];
    try std.testing.expect(std.mem.startsWith(u8, output, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "Content-Length: 5") != null);
    try std.testing.expect(std.mem.endsWith(u8, output, "hello"));
}

test "run serves embedded index at slash on loopback ephemeral port" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);

    const bound_port = server.socket.address.getPort();

    const Harness = struct {
        port: u16,
        io: std.Io,
        status_line: [64]u8 = undefined,
        status_len: usize = 0,

        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.connectAndRequest() catch {};
        }

        fn connectAndRequest(self: *@This()) !void {
            const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(self.port) };
            var stream = try net.IpAddress.connect(&address, self.io, .{ .mode = .stream });

            var write_buffer: [256]u8 = undefined;
            var stream_writer = stream.writer(self.io, &write_buffer);
            try stream_writer.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try stream_writer.interface.flush();

            var read_buffer: [4096]u8 = undefined;
            var stream_reader = stream.reader(self.io, &read_buffer);
            const line = stream_reader.interface.takeDelimiterExclusive('\n') catch "";
            const copy_len = @min(line.len, self.status_line.len);
            @memcpy(self.status_line[0..copy_len], line[0..copy_len]);
            self.status_len = copy_len;

            stream.close(self.io);
        }
    };

    var harness: Harness = .{ .port = bound_port, .io = io };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Harness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);

    thread.join();

    const status = harness.status_line[0..harness.status_len];
    try std.testing.expect(std.mem.indexOf(u8, status, "HTTP/1.1 200 OK") != null);
}

test "handleConnection returns 404 for unknown route" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    const Harness = struct {
        port: u16,
        io: std.Io,
        status_line: [64]u8 = undefined,
        status_len: usize = 0,

        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.connectAndRequest() catch {};
        }

        fn connectAndRequest(self: *@This()) !void {
            const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(self.port) };
            var stream = try net.IpAddress.connect(&address, self.io, .{ .mode = .stream });

            var write_buffer: [256]u8 = undefined;
            var stream_writer = stream.writer(self.io, &write_buffer);
            try stream_writer.interface.writeAll("GET /missing HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try stream_writer.interface.flush();

            var read_buffer: [4096]u8 = undefined;
            var stream_reader = stream.reader(self.io, &read_buffer);
            const line = stream_reader.interface.takeDelimiterExclusive('\n') catch "";
            const copy_len = @min(line.len, self.status_line.len);
            @memcpy(self.status_line[0..copy_len], line[0..copy_len]);
            self.status_len = copy_len;

            stream.close(self.io);
        }
    };

    var harness: Harness = .{ .port = bound_port, .io = io };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Harness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);

    thread.join();

    const status = harness.status_line[0..harness.status_len];
    try std.testing.expect(std.mem.indexOf(u8, status, "HTTP/1.1 404 Not Found") != null);
}

test "handleConnection rejects unsupported methods" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    const Harness = struct {
        port: u16,
        io: std.Io,
        status_line: [64]u8 = undefined,
        status_len: usize = 0,

        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.connectAndRequest() catch {};
        }

        fn connectAndRequest(self: *@This()) !void {
            const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(self.port) };
            var stream = try net.IpAddress.connect(&address, self.io, .{ .mode = .stream });

            var write_buffer: [256]u8 = undefined;
            var stream_writer = stream.writer(self.io, &write_buffer);
            try stream_writer.interface.writeAll("POST / HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try stream_writer.interface.flush();

            var read_buffer: [4096]u8 = undefined;
            var stream_reader = stream.reader(self.io, &read_buffer);
            const line = stream_reader.interface.takeDelimiterExclusive('\n') catch "";
            const copy_len = @min(line.len, self.status_line.len);
            @memcpy(self.status_line[0..copy_len], line[0..copy_len]);
            self.status_len = copy_len;

            stream.close(self.io);
        }
    };

    var harness: Harness = .{ .port = bound_port, .io = io };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Harness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);

    thread.join();

    const status = harness.status_line[0..harness.status_len];
    try std.testing.expect(std.mem.indexOf(u8, status, "HTTP/1.1 405 Method Not Allowed") != null);
}

test "handleConnection rejects oversized request lines" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    const Harness = struct {
        port: u16,
        io: std.Io,
        status_line: [64]u8 = undefined,
        status_len: usize = 0,

        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.connectAndRequest() catch {};
        }

        fn connectAndRequest(self: *@This()) !void {
            const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(self.port) };
            var stream = try net.IpAddress.connect(&address, self.io, .{ .mode = .stream });

            var write_buffer: [8192]u8 = undefined;
            var stream_writer = stream.writer(self.io, &write_buffer);
            const long_path: [5000]u8 = @splat('A');
            const request = try std.fmt.bufPrint(&write_buffer, "GET /{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{long_path});
            try stream_writer.interface.writeAll(request);
            try stream_writer.interface.flush();

            var read_buffer: [4096]u8 = undefined;
            var stream_reader = stream.reader(self.io, &read_buffer);
            const line = stream_reader.interface.takeDelimiterExclusive('\n') catch "";
            const copy_len = @min(line.len, self.status_line.len);
            @memcpy(self.status_line[0..copy_len], line[0..copy_len]);
            self.status_len = copy_len;

            stream.close(self.io);
        }
    };

    var harness: Harness = .{ .port = bound_port, .io = io };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Harness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);

    thread.join();

    const status = harness.status_line[0..harness.status_len];
    try std.testing.expect(std.mem.indexOf(u8, status, "HTTP/1.1 400 Bad Request") != null);
}

test "run reports bind failure and exits non-zero" {
    const io = std.testing.io;

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [512]u8 = undefined;
    const stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const options: serve_options.ServeOptions = .{
        .directory = "/tmp",
        .host = "not.an.ipv4.address",
        .port = 0,
        .interval_seconds = 5,
    };

    const code = try run(io, options, @constCast(&stdout), &stderr);
    try std.testing.expectEqual(serve_options.ExitCode.failure, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "cannot bind") != null);
}

test "writeStartupReport prints root, artifact count, open url, bind, and interval" {
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var stdout_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);

    const options: serve_options.ServeOptions = .{
        .directory = "/tmp/example",
        .host = "0.0.0.0",
        .port = 27004,
        .interval_seconds = 5,
    };

    try writeStartupReport(&stdout, options, 27004, &scanner_ctx.scanner);
    const out = stdout_buffer[0..stdout.end];

    try std.testing.expect(std.mem.indexOf(u8, out, "matcha serve: root /tmp/example") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "serving 0 artifacts") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "http://127.0.0.1:27004/") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "listening on 0.0.0.0:27004") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "refresh every 5s") != null);
}

test "writeStartupReport uses singular 'artifact' for one entry" {
    var scanner_ctx = try testScannerWithOneArtifact();
    defer scanner_ctx.deinit();

    var stdout_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);

    const options: serve_options.ServeOptions = .{
        .directory = scanner_ctx.scanner.root,
        .host = "127.0.0.1",
        .port = 27004,
        .interval_seconds = 5,
    };

    try writeStartupReport(&stdout, options, 27004, &scanner_ctx.scanner);
    const out = stdout_buffer[0..stdout.end];
    try std.testing.expect(std.mem.indexOf(u8, out, "serving 1 artifact at") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "http://127.0.0.1:27004/") != null);
}

fn testScannerWithOneArtifact() !TestScanner {
    const io = std.testing.io;
    const tmp = std.testing.tmpDir(.{});
    const root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    errdefer std.testing.allocator.free(root);
    try tmp.dir.writeFile("plan.html", minimalPlanHtml());
    var scanner = serve_catalog.Scanner.init(
        io,
        std.testing.allocator,
        root,
        5,
        serve_catalog.scan,
    );
    scanner.initialScan();
    return .{ .tmp = tmp, .scanner = scanner, .root = root };
}

fn minimalPlanHtml() []const u8 {
    return "<!DOCTYPE html><html><head></head><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">{\"title\":\"x\"}</script>" ++
        "</body></html>";
}

const FullResponseHarness = struct {
    port: u16,
    io: std.Io,
    request: []const u8,
    response: [16384]u8 = undefined,
    response_len: usize = 0,

    fn run(ctx: *anyopaque) void {
        const self: *FullResponseHarness = @ptrCast(@alignCast(ctx));
        self.connectAndRequest() catch {};
    }

    fn connectAndRequest(self: *FullResponseHarness) !void {
        const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(self.port) };
        var stream = try net.IpAddress.connect(&address, self.io, .{ .mode = .stream });

        var write_buffer: [256]u8 = undefined;
        var stream_writer = stream.writer(self.io, &write_buffer);
        try stream_writer.interface.writeAll(self.request);
        try stream_writer.interface.flush();

        var read_buffer: [4096]u8 = undefined;
        var stream_reader = stream.reader(self.io, &read_buffer);
        var total: usize = 0;
        while (total < self.response.len) {
            const got = stream_reader.interface.readSliceShort(self.response[total..]) catch break;
            if (got == 0) break;
            total += got;
        }
        self.response_len = total;

        stream.close(self.io);
    }
};

fn writePlanArtifactFixture(dir: std.Io.Dir, name: []const u8) !void {
    const html =
        \\<!DOCTYPE html><html><head><title>Plan Fixture</title></head><body>
        \\<script type="application/json" id="plan-data">{"title":"Fixture","project":"demo"}</script>
        \\</body></html>
    ;
    try dir.writeFile(name, html);
}

test "handleConnection streams artifact bytes exactly at /artifacts/<rel>" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "plan.html");
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/plan.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "Content-Type: text/html; charset=utf-8") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "Content-Length: 168") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "X-Content-Type-Options: nosniff") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "Cache-Control: no-cache, no-store, must-revalidate") != null);

    const body_start = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    var file_bytes: [256]u8 = undefined;
    const n = scanner_ctx.tmp.dir.readFile(io, "plan.html", &file_bytes) catch return error.ReadFixtureFailed;
    try std.testing.expectEqualStrings(file_bytes[0..n], body);
}

test "handleConnection streams nested artifact with spaces and unicode" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    const sub_dir = scanner_ctx.tmp.dir.makeOpenPath(io, "café sub", .{}) catch return error.MakePathFailed;
    _ = sub_dir;
    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "café sub/plan.html");
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    const url = "GET /artifacts/caf%C3%A9%20sub/plan.html HTTP/1.1\r\nHost: localhost\r\n\r\n";
    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = url,
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "Content-Type: text/html; charset=utf-8") != null);

    const body_start = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    var file_bytes: [256]u8 = undefined;
    const n = scanner_ctx.tmp.dir.readFile(io, "café sub/plan.html", &file_bytes) catch return error.ReadFixtureFailed;
    try std.testing.expectEqualStrings(file_bytes[0..n], body);
}

test "handleConnection returns 404 for missing artifact" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/does-not-exist.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
}

test "handleConnection returns 404 for parent traversal in artifact route" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "plan.html");
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/../secret.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
}

test "handleConnection returns 404 for malformed encoding in artifact route" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/a%ZZb.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
}

test "handleConnection serves empty artifact file with zero content length" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try scanner_ctx.tmp.dir.writeFile(
        "empty.html",
        "<script type=\"application/json\" id=\"plan-data\">{\"title\":\"x\"}</script>",
    );
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/empty.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "Content-Length: 69") != null);

    const body_start = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    try std.testing.expectEqual(@as(usize, 69), body.len);
    try std.testing.expectEqualStrings(
        "<script type=\"application/json\" id=\"plan-data\">{\"title\":\"x\"}</script>",
        body,
    );
}

test "handleConnection refuses non-catalog HTML under root" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try scanner_ctx.tmp.dir.writeFile(
        "plain.html",
        "<html><body>not a matcha artifact</body></html>",
    );
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/plain.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "not a matcha artifact") == null);
}

test "handleConnection refuses non-HTML file under root" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try scanner_ctx.tmp.dir.writeFile("notes.txt", "secret notes");
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/notes.txt HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "secret notes") == null);
}

test "handleConnection refuses request for a directory under root" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    _ = scanner_ctx.tmp.dir.makeOpenPath(io, "subdir", .{}) catch return error.MakePathFailed;
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/subdir HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
}

test "handleConnection refuses artifact replaced by outside-root symlink" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "plan.html");
    scanner_ctx.scanner.runScan();

    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile("secret.txt", "outside-root secret");

    scanner_ctx.tmp.dir.deleteFile(io, "plan.html") catch return error.DeleteFailed;
    const symlink_target = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/secret.txt",
        .{outside.dir.path.?},
    );
    defer std.testing.allocator.free(symlink_target);
    scanner_ctx.tmp.dir.symLink(
        io,
        symlink_target,
        "plan.html",
        .{},
    ) catch return;

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/plan.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "outside-root secret") == null);
}

test "handleConnection serves regenerated artifact at same relative path" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "plan.html");
    scanner_ctx.scanner.runScan();

    const regenerated =
        \\<!DOCTYPE html><html><head><title>Regenerated</title></head><body>
        \\<script type="application/json" id="plan-data">{"title":"New","project":"demo"}</script>
        \\</body></html>
    ;
    try scanner_ctx.tmp.dir.writeFile("plan.html", regenerated);
    scanner_ctx.scanner.runScan();

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/plan.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);

    const body_start = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    try std.testing.expectEqualStrings(regenerated, body);
}

test "handleConnection artifact errors omit the absolute root" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    const root_abs = scanner_ctx.tmp.dir.path.?;

    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);
    const bound_port = server.socket.address.getPort();

    var harness: FullResponseHarness = .{
        .port = bound_port,
        .io = io,
        .request = "GET /artifacts/missing.html HTTP/1.1\r\nHost: localhost\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, FullResponseHarness.run, .{&harness});

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, root_abs) == null);
}
