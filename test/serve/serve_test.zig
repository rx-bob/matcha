const std = @import("std");
const subject = @import("../../src/serve/serve.zig");
const assets = subject.assets;
const handleConnection = subject.handleConnection;
const net = subject.net;
const resolveAddress = subject.resolveAddress;
const run = subject.run;
const serve_catalog = subject.serve_catalog;
const serve_options = subject.serve_options;
const writeIndexResponse = subject.writeIndexResponse;
const writeStartupReport = subject.writeStartupReport;
const writeStatus = subject.writeStatus;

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
    try expectContains(output, "Content-Type: text/html; charset=utf-8");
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
    const expected_len = try std.fmt.parseInt(usize, cl_str, 10);
    const header_end = std.mem.indexOf(u8, output, "\r\n\r\n").? + 4;
    try std.testing.expectEqual(expected_len, output.len - header_end);
}

test "writeIndexResponse makes no external network requests" {
    var buffer: [65536]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeIndexResponse(&writer);
    const output = buffer[0..writer.end];

    try std.testing.expect(std.mem.indexOf(u8, output, "src=\"http") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "href=\"http") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "url(http") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "@import url(") == null);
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

            var drain: [4096]u8 = undefined;
            while (true) {
                const count = stream_reader.interface.readSliceShort(&drain) catch break;
                if (count < drain.len) break;
            }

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
            try stream_writer.interface.writeAll(
                "GET /missing HTTP/1.1\r\nHost: localhost\r\n\r\n",
            );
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
            var request_buffer: [8192]u8 = undefined;
            const request = try std.fmt.bufPrint(
                &request_buffer,
                "GET /{s} HTTP/1.1\r\nHost: localhost\r\n\r\n",
                .{long_path},
            );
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
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const options: serve_options.ServeOptions = .{
        .directory = "/tmp",
        .host = "not.an.ipv4.address",
        .port = 0,
        .interval_seconds = 5,
    };

    const code = try run(std.testing.allocator, io, options, &stdout, &stderr);
    try std.testing.expectEqual(serve_options.ExitCode.failure, code);
    try expectContains(stderr_buffer[0..stderr.end], "cannot resolve");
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

test "handleConnection streams artifact bytes exactly at /artifacts/<rel>" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "plan.html");
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try expectContains(response, "Content-Type: text/html; charset=utf-8");
    const content_length = try std.fmt.allocPrint(
        std.testing.allocator,
        "Content-Length: {d}",
        .{planArtifactFixtureHtml().len},
    );
    defer std.testing.allocator.free(content_length);
    try std.testing.expect(std.mem.indexOf(u8, response, content_length) != null);
    try expectContains(response, "X-Content-Type-Options: nosniff");
    try expectContains(response, "Cache-Control: no-cache, no-store, must-revalidate");

    const body_start = std.mem.indexOf(
        u8,
        response,
        "\r\n\r\n",
    ) orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    var file_bytes: [256]u8 = undefined;
    const file_slice = scanner_ctx.tmp.dir.readFile(
        io,
        "plan.html",
        &file_bytes,
    ) catch return error.ReadFixtureFailed;
    try std.testing.expectEqualStrings(file_slice, body);
}

test "handleConnection streams nested artifact with spaces and unicode" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    scanner_ctx.tmp.dir.createDirPath(io, "café sub") catch return error.MakePathFailed;
    try writePlanArtifactFixture(scanner_ctx.tmp.dir, "café sub/plan.html");
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try expectContains(response, "Content-Type: text/html; charset=utf-8");

    const body_start = std.mem.indexOf(
        u8,
        response,
        "\r\n\r\n",
    ) orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    var file_bytes: [256]u8 = undefined;
    const file_slice = scanner_ctx.tmp.dir.readFile(
        io,
        "café sub/plan.html",
        &file_bytes,
    ) catch return error.ReadFixtureFailed;
    try std.testing.expectEqualStrings(file_slice, body);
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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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

    try writeFile(
        &scanner_ctx.tmp,
        "empty.html",
        "<script type=\"application/json\" id=\"plan-data\">{\"title\":\"x\"}</script>",
    );
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "Content-Length: 69") != null);

    const body_start = std.mem.indexOf(
        u8,
        response,
        "\r\n\r\n",
    ) orelse return error.NoBodyDelimiter;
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

    try writeFile(
        &scanner_ctx.tmp,
        "plain.html",
        "<html><body>not a matcha artifact</body></html>",
    );
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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

    try writeFile(&scanner_ctx.tmp, "notes.txt", "secret notes");
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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

    scanner_ctx.tmp.dir.createDirPath(io, "subdir") catch return error.MakePathFailed;
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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
    scanner_ctx.scanner.runScan(std.testing.allocator);

    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try writeFile(&outside, "secret.txt", "outside-root secret");

    scanner_ctx.tmp.dir.deleteFile(io, "plan.html") catch return error.DeleteFailed;
    const outside_root = try tmpRoot(std.testing.allocator, &outside);
    defer std.testing.allocator.free(outside_root);
    const symlink_target = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/secret.txt",
        .{outside_root},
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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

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
    scanner_ctx.scanner.runScan(std.testing.allocator);

    const regenerated =
        \\<!DOCTYPE html><html><head><title>Regenerated</title></head><body>
        \\<script type="application/json" id="plan-data">{"title":"New","project":"demo"}</script>
        \\</body></html>
    ;
    try writeFile(&scanner_ctx.tmp, "plan.html", regenerated);
    scanner_ctx.scanner.runScan(std.testing.allocator);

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);

    const body_start = std.mem.indexOf(
        u8,
        response,
        "\r\n\r\n",
    ) orelse return error.NoBodyDelimiter;
    const body = response[body_start + 4 ..];
    try std.testing.expectEqualStrings(regenerated, body);
}

test "handleConnection artifact errors omit the absolute root" {
    const io = std.testing.io;
    var scanner_ctx = try testScanner();
    defer scanner_ctx.deinit();

    const root_abs = scanner_ctx.root;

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
    const thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        FullResponseHarness.run,
        .{&harness},
    );

    const stream = try server.accept(io);
    try handleConnection(std.testing.allocator, io, stream, &scanner_ctx.scanner);
    stream.close(io);
    thread.join();

    const response = harness.response[0..harness.response_len];
    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 404 Not Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, root_abs) == null);
}

const TestScanner = struct {
    tmp: std.testing.TmpDir,
    scanner: serve_catalog.Scanner,
    root: []u8,

    fn deinit(self: *TestScanner) void {
        self.scanner.stop(std.testing.allocator);
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

pub fn testScanner() !TestScanner {
    const io = std.testing.io;
    const tmp = std.testing.tmpDir(.{});
    const root = try tmpRoot(std.testing.allocator, &tmp);
    errdefer std.testing.allocator.free(root);
    var scanner = serve_catalog.Scanner.init(
        io,
        root,
        5,
        serve_catalog.scan,
    );
    scanner.initialScan(std.testing.allocator);
    return .{ .tmp = tmp, .scanner = scanner, .root = root };
}

pub fn testScannerWithOneArtifact() !TestScanner {
    const io = std.testing.io;
    const tmp = std.testing.tmpDir(.{});
    const root = try tmpRoot(std.testing.allocator, &tmp);
    errdefer std.testing.allocator.free(root);
    try writeFile(&tmp, "plan.html", minimalPlanHtml());
    var scanner = serve_catalog.Scanner.init(
        io,
        root,
        5,
        serve_catalog.scan,
    );
    scanner.initialScan(std.testing.allocator);
    return .{ .tmp = tmp, .scanner = scanner, .root = root };
}

fn minimalPlanHtml() []const u8 {
    return "<!DOCTYPE html><html><head></head><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">{\"title\":\"x\"}</script>" ++
        "</body></html>";
}

pub const FullResponseHarness = struct {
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

pub fn planArtifactFixtureHtml() []const u8 {
    return "<!DOCTYPE html><html><head><title>Plan Fixture</title></head><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">" ++
        "{\"title\":\"Fixture\",\"project\":\"demo\"}</script>" ++
        "</body></html>";
}

pub fn writePlanArtifactFixture(dir: std.Io.Dir, name: []const u8) !void {
    try writeDirFile(dir, name, planArtifactFixtureHtml());
}

fn tmpRoot(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
}

fn writeFile(tmp: *const std.testing.TmpDir, path: []const u8, data: []const u8) !void {
    try writeDirFile(tmp.dir, path, data);
}

fn writeDirFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}
