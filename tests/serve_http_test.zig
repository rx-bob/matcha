const std = @import("std");
const matcha = @import("matcha");
const net = std.Io.net;

const Harness = struct {
    port: u16,
    io: std.Io,
    request: []const u8,
    status_line: [64]u8 = undefined,
    status_len: usize = 0,

    fn run(ctx: *anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(ctx));
        self.connectAndRequest() catch {};
    }

    fn connectAndRequest(self: *Harness) !void {
        const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(self.port) };
        var stream = try net.IpAddress.connect(&address, self.io, .{ .mode = .stream });

        var write_buffer: [512]u8 = undefined;
        var stream_writer = stream.writer(self.io, &write_buffer);
        try stream_writer.interface.writeAll(self.request);
        try stream_writer.interface.flush();

        var read_buffer: [4096]u8 = undefined;
        var stream_reader = stream.reader(self.io, &read_buffer);
        const line = stream_reader.interface.takeDelimiter('\n') catch "" orelse "";
        const copy_len = @min(line.len, self.status_line.len);
        @memcpy(self.status_line[0..copy_len], line[0..copy_len]);
        self.status_len = copy_len;

        stream.close(self.io);
    }
};

fn requestStatus(
    io: std.Io,
    scanner: *matcha.serve_catalog.Scanner,
    request: []const u8,
    status_buffer: *[64]u8,
) ![]const u8 {
    var server = try net.IpAddress.listen(
        &.{ .ip4 = net.Ip4Address.loopback(0) },
        io,
        .{ .reuse_address = true },
    );
    defer server.deinit(io);

    var harness: Harness = .{
        .port = server.socket.address.getPort(),
        .io = io,
        .request = request,
    };
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Harness.run, .{&harness});

    const stream = try server.accept(io);
    try matcha.serve.handleConnection(io, stream, scanner);
    stream.close(io);
    thread.join();

    const len = @min(harness.status_len, status_buffer.len);
    @memcpy(status_buffer[0..len], harness.status_line[0..len]);
    return status_buffer[0..len];
}

test "handleConnection answers a normal request with headers" {
    const io = std.testing.io;
    var scanner = matcha.serve_catalog.Scanner.init(io, std.testing.allocator, "/", 5, matcha.serve_catalog.scan);
    defer scanner.stop();

    var status_buffer: [64]u8 = undefined;
    const status = try requestStatus(
        io,
        &scanner,
        "GET / HTTP/1.1\r\nHost: localhost\r\nAccept: text/html\r\n\r\n",
        &status_buffer,
    );
    try std.testing.expect(std.mem.indexOf(u8, status, "HTTP/1.1 200 OK") != null);
}

test "handleConnection drains request headers" {
    const io = std.testing.io;
    var scanner = matcha.serve_catalog.Scanner.init(io, std.testing.allocator, "/", 5, matcha.serve_catalog.scan);
    defer scanner.stop();

    // The header line exceeds the handler's 4096 byte read buffer. It is only
    // seen at all once the handler consumes the request line's delimiter and
    // drains every header line.
    const prefix = "GET / HTTP/1.1\r\nHost: localhost\r\nX-Long: ";
    const suffix = "\r\n\r\n";
    var request_buffer: [prefix.len + 5000 + suffix.len]u8 = undefined;
    @memset(request_buffer[prefix.len .. prefix.len + 5000], 'A');
    @memcpy(request_buffer[0..prefix.len], prefix);
    @memcpy(request_buffer[prefix.len + 5000 ..], suffix);
    var status_buffer: [64]u8 = undefined;
    const status = try requestStatus(io, &scanner, &request_buffer, &status_buffer);
    try std.testing.expect(std.mem.indexOf(u8, status, "HTTP/1.1 400 Bad Request") != null);
}
