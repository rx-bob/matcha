const std = @import("std");
const protocol = @import("lsp_protocol.zig");

const c = std.c;
const max_incoming_messages = 1024;
const io_chunk_bytes = 8192;
const max_open_documents = 1024;

pub const Client = struct {
    child: std.process.Child,
    next_id: u32 = 1,
    opened: std.StringHashMapUnmanaged(void) = .empty,
    incoming: [io_chunk_bytes]u8 = undefined,
    begin: usize = 0,
    end: usize = 0,
    healthy: bool = true,
    partial_read: bool = false,
    stop: ?*const std.atomic.Value(bool) = null,

    pub fn start(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, root: []const u8, root_uri: []const u8) !Client {
        return startCancellable(allocator, io, argv, root, root_uri, null, false);
    }

    pub fn startCancellable(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, root: []const u8, root_uri: []const u8, stop: ?*const std.atomic.Value(bool), java: bool) !Client {
        std.debug.assert(argv.len > 0);
        var client: Client = .{ .child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = root },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }), .stop = stop };
        errdefer client.release(allocator, io);
        try nonblocking(client.child.stdin.?.handle);
        try nonblocking(client.child.stdout.?.handle);
        const deadline = deadlineAfter(io, if (java) 120_000 else 45_000);
        const initialized = try client.request(allocator, io, deadline, "initialize", .{
            .processId = null,
            .rootUri = root_uri,
            .capabilities = .{
                .general = .{ .positionEncodings = &.{"utf-16"} },
                .workspace = .{ .configuration = true, .workspaceFolders = true, .applyEdit = false },
                .textDocument = .{
                    .definition = .{ .linkSupport = true },
                    .hover = .{ .contentFormat = &.{ "markdown", "plaintext" } },
                },
            },
            .workspaceFolders = &.{.{ .uri = root_uri, .name = std.fs.path.basename(root) }},
            .initializationOptions = if (java) .{
                .extendedClientCapabilities = .{ .classFileContentsSupport = true },
                .settings = .{
                    .java = .{
                        .autobuild = .{ .enabled = false },
                        .import = .{ .gradle = .{ .enabled = false } },
                    },
                },
            } else null,
        });
        defer initialized.deinit();
        if (protocol.field(initialized.value, "capabilities")) |capabilities| {
            if (protocol.field(capabilities, "positionEncoding")) |encoding| {
                if (encoding != .string or !std.mem.eql(u8, encoding.string, "utf-16")) return error.UnsupportedPositionEncoding;
            }
        }
        try client.notify(allocator, io, deadline, "initialized", struct {}{});
        if (java) try client.awaitJavaReady(allocator, io, deadline);
        return client;
    }

    fn awaitJavaReady(self: *Client, allocator: std.mem.Allocator, io: std.Io, deadline: i96) !void {
        for (0..max_incoming_messages) |_| {
            const message = try self.read(allocator, io, deadline);
            defer allocator.free(message);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, message, .{});
            defer parsed.deinit();
            const method = protocol.field(parsed.value, "method") orelse continue;
            if (method != .string) continue;
            const params = protocol.field(parsed.value, "params");
            if (protocol.field(parsed.value, "id")) |id| {
                try self.reply(allocator, io, deadline, id, method.string, params);
                continue;
            }
            if (std.mem.eql(u8, method.string, "language/status")) {
                const status = protocol.field(params orelse continue, "type") orelse continue;
                if (status != .string) continue;
                if (std.mem.eql(u8, status.string, "ServiceReady")) return;
                if (std.mem.eql(u8, status.string, "Error")) return error.LanguageServerStartupFailed;
            }
        }
        return error.TooManyLspMessages;
    }

    pub fn deinit(self: *Client, allocator: std.mem.Allocator, io: std.Io) void {
        self.stop = null;
        if (self.healthy) {
            const deadline = deadlineAfter(io, 500);
            if (self.request(allocator, io, deadline, "shutdown", null)) |shutdown_response| {
                defer shutdown_response.deinit();
                self.notify(allocator, io, deadline, "exit", null) catch {};
                if (self.child.stdout) |output| waitFor(io, deadline, output.handle, c.POLL.IN, null) catch {};
            } else |_| {}
        }
        self.release(allocator, io);
    }

    fn release(self: *Client, allocator: std.mem.Allocator, io: std.Io) void {
        self.child.kill(io);
        var keys = self.opened.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.opened.deinit(allocator);
    }

    pub fn didOpen(self: *Client, allocator: std.mem.Allocator, io: std.Io, deadline: i96, uri: []const u8, language: []const u8, content: []const u8) !void {
        if (self.opened.contains(uri)) return;
        if (self.opened.count() >= max_open_documents) return error.OpenDocumentLimit;
        const owned = try allocator.dupe(u8, uri);
        errdefer allocator.free(owned);
        try self.opened.ensureUnusedCapacity(allocator, 1);
        try self.notify(allocator, io, deadline, "textDocument/didOpen", .{
            .textDocument = .{ .uri = uri, .languageId = language, .version = 1, .text = content },
        });
        self.opened.putAssumeCapacityNoClobber(owned, {});
    }

    pub fn notify(self: *Client, allocator: std.mem.Allocator, io: std.Io, deadline: i96, method: []const u8, params: anytype) !void {
        if (!self.healthy) return error.LanguageServerDisconnected;
        const body = try protocol.notificationAlloc(allocator, method, params);
        defer allocator.free(body);
        self.write(io, deadline, body) catch |err| {
            self.healthy = false;
            return err;
        };
    }

    pub fn request(self: *Client, allocator: std.mem.Allocator, io: std.Io, deadline: i96, method: []const u8, params: anytype) !std.json.Parsed(std.json.Value) {
        if (!self.healthy) return error.LanguageServerDisconnected;
        const id = self.next_id;
        self.next_id = std.math.add(u32, id, 1) catch return error.MessageIdLimit;
        const body = try protocol.requestAlloc(allocator, id, method, params);
        defer allocator.free(body);
        var recoverable = false;
        errdefer if (!recoverable) {
            self.healthy = false;
        };
        try self.write(io, deadline, body);
        for (0..max_incoming_messages) |_| {
            const message = self.read(allocator, io, deadline) catch |err| {
                recoverable = err == error.LanguageServerTimeout and !self.partial_read;
                return err;
            };
            defer allocator.free(message);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, message, .{ .allocate = .alloc_always, .max_value_len = protocol.max_message_bytes });
            const response = parsed.value;
            const response_id = protocol.field(response, "id") orelse {
                parsed.deinit();
                continue;
            };
            if (protocol.field(response, "method")) |incoming_method| {
                defer parsed.deinit();
                if (incoming_method == .string) try self.reply(allocator, io, deadline, response_id, incoming_method.string, protocol.field(response, "params"));
                continue;
            }
            if (response_id == .integer and response_id.integer == id) {
                if (protocol.field(response, "error") != null) {
                    parsed.deinit();
                    recoverable = true;
                    return error.LanguageServerRejectedRequest;
                }
                if (protocol.field(response, "result") != null) return parsed;
                parsed.deinit();
                return error.InvalidLspResponse;
            }
            parsed.deinit();
        }
        return error.TooManyLspMessages;
    }

    fn reply(self: *Client, allocator: std.mem.Allocator, io: std.Io, deadline: i96, id: std.json.Value, method: []const u8, params: ?std.json.Value) !void {
        const configuration: [128]std.json.Value = @splat(.null);
        var items_count: ?usize = null;
        if (std.mem.eql(u8, method, "workspace/configuration")) {
            if (params) |value| {
                if (protocol.field(value, "items")) |items| {
                    if (items == .array and items.array.items.len <= configuration.len) items_count = items.array.items.len;
                }
            }
        }
        const body = if (items_count) |count|
            try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .result = configuration[0..count] }, .{})
        else if (std.mem.eql(u8, method, "workspace/applyEdit"))
            try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .result = .{ .applied = false } }, .{})
        else
            try std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .result = null }, .{});
        defer allocator.free(body);
        try self.write(io, deadline, body);
    }

    fn write(self: *Client, io: std.Io, deadline: i96, body: []const u8) !void {
        if (body.len == 0 or body.len > protocol.max_message_bytes) return error.InvalidLspFrame;
        const fd = self.child.stdin.?.handle;
        var header_buffer: [64]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buffer, "Content-Length: {d}\r\n\r\n", .{body.len});
        for ([_][]const u8{ header, body }) |bytes| {
            var remaining = bytes;
            while (remaining.len > 0) {
                try waitFor(io, deadline, fd, c.POLL.OUT, self.stop);
                const written = c.write(fd, remaining.ptr, remaining.len);
                if (written > 0) {
                    remaining = remaining[@intCast(written)..];
                } else switch (std.posix.errno(written)) {
                    .INTR, .AGAIN => continue,
                    else => return error.LanguageServerDisconnected,
                }
            }
        }
    }

    fn fill(self: *Client, io: std.Io, deadline: i96) !void {
        const fd = self.child.stdout.?.handle;
        while (true) {
            try waitFor(io, deadline, fd, c.POLL.IN, self.stop);
            const count = c.read(fd, &self.incoming, self.incoming.len);
            if (count > 0) {
                self.begin = 0;
                self.end = @intCast(count);
                return;
            }
            if (count == 0) return error.LanguageServerDisconnected;
            switch (std.posix.errno(count)) {
                .INTR, .AGAIN => continue,
                else => return error.LanguageServerDisconnected,
            }
        }
    }

    fn read(self: *Client, allocator: std.mem.Allocator, io: std.Io, deadline: i96) ![]u8 {
        var header: [protocol.max_header_bytes]u8 = undefined;
        for (&header, 0..) |*byte, i| {
            if (self.begin == self.end) try self.fill(io, deadline);
            self.partial_read = true;
            byte.* = self.incoming[self.begin];
            self.begin += 1;
            const prefix = header[0 .. i + 1];
            if (!std.mem.endsWith(u8, prefix, "\r\n\r\n")) continue;
            const length = try protocol.contentLength(prefix);
            const body = try allocator.alloc(u8, length);
            errdefer allocator.free(body);
            var offset: usize = 0;
            while (offset < body.len) {
                if (self.begin == self.end) try self.fill(io, deadline);
                const count = @min(body.len - offset, self.end - self.begin);
                @memcpy(body[offset..][0..count], self.incoming[self.begin..][0..count]);
                self.begin += count;
                offset += count;
            }
            self.partial_read = false;
            return body;
        }
        return error.InvalidLspFrame;
    }
};

pub fn deadlineAfter(io: std.Io, milliseconds: u32) i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds() + @as(i96, milliseconds) * std.time.ns_per_ms;
}

fn nonblocking(fd: std.posix.fd_t) !void {
    const pattern: std.c.O = .{ .NONBLOCK = true };
    const mask: u32 = @bitCast(pattern);
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(mask))) < 0) return error.FailedToConfigureLspPipe;
}

fn waitFor(io: std.Io, deadline: i96, fd: std.posix.fd_t, events: i16, stop: ?*const std.atomic.Value(bool)) !void {
    var item: c.pollfd = .{ .fd = fd, .events = events, .revents = 0 };
    while (true) {
        if (stop) |flag| if (flag.load(.acquire)) return error.LanguageServerStopped;
        const remaining = deadline - std.Io.Clock.awake.now(io).toNanoseconds();
        if (remaining <= 0) return error.LanguageServerTimeout;
        const milliseconds: c_int = @intCast(@min(if (stop != null) @as(c_int, 100) else std.math.maxInt(c_int), @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
        const ready = c.poll((&item)[0..1], 1, milliseconds);
        if (ready == 0) continue;
        if (ready < 0 and std.posix.errno(ready) == .INTR) continue;
        if (ready < 0 or item.revents & events == 0) return error.LanguageServerDisconnected;
        return;
    }
}
