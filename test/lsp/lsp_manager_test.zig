const std = @import("std");
const subject = @import("../../src/lsp/lsp_manager.zig");
const protocol = @import("../../src/lsp/lsp_protocol.zig");

fn executablePath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}/mock-lsp", .{ cwd, tmp.sub_path });
}

fn writeMockServer(tmp: *const std.testing.TmpDir) !void {
    const script =
        \\#!/usr/bin/env python3
        \\import json
        \\import sys
        \\source = sys.stdin.buffer
        \\sink = sys.stdout.buffer
        \\while True:
        \\    headers = {}
        \\    while True:
        \\        line = source.readline()
        \\        if not line:
        \\            sys.exit(0)
        \\        if line in (b"\r\n", b"\n"):
        \\            break
        \\        key, value = line.decode("ascii").split(":", 1)
        \\        headers[key.lower()] = value.strip()
        \\    message = json.loads(source.read(int(headers["content-length"])))
        \\    if "id" not in message:
        \\        continue
        \\    method = message["method"]
        \\    if method == "initialize":
        \\        result = {"capabilities": {"positionEncoding": "utf-16"}}
        \\    elif method == "shutdown":
        \\        result = None
        \\    elif method == "textDocument/hover":
        \\        result = {"contents": {"kind": "markdown", "value": "manager hover response"}}
        \\    elif method == "textDocument/definition":
        \\        position = {"line": 0, "character": 0}
        \\        result = [{"uri": "jdt://contents/java.base/Library.class", "range": {"start": position, "end": position}}]
        \\    elif method == "java/classFileContents":
        \\        result = "class Library {}"
        \\    elif method == "textDocument/references":
        \\        position = {"line": 0, "character": 0}
        \\        result = [{"uri": "jar:file:///dependency.jar!/Library.java", "range": {"start": position, "end": position}}]
        \\    else:
        \\        result = []
        \\    body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}).encode()
        \\    sink.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        \\    sink.flush()
    ;
    const file = try tmp.dir.createFile(std.testing.io, "mock-lsp", .{ .permissions = .executable_file });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, script);
}

fn tick() void {
    std.Io.Clock.Duration.sleep(.{ .raw = std.Io.Duration.fromMilliseconds(1), .clock = .awake }, std.testing.io) catch {};
}

test "manager keeps navigation lazy and serves mock hover after warmup" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeMockServer(&tmp);
    const executable = try executablePath(allocator, &tmp);
    defer allocator.free(executable);
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const root = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    defer allocator.free(root);

    var manager = subject.Manager.init(allocator, std.testing.io);
    manager.program_override = executable;
    defer manager.deinit();

    const cold = try manager.status(root, "first", .java, false);
    try std.testing.expectEqual(subject.State.idle, cold.state);
    const warming = try manager.status(root, "first", .java, true);
    try std.testing.expect(warming.state == .warming_up or warming.state == .ready);

    var ready = warming;
    for (0..5000) |_| {
        ready = try manager.status(root, "first", .java, false);
        if (ready.state == .ready or ready.state == .unavailable) break;
        tick();
    }
    try std.testing.expectEqual(subject.State.ready, ready.state);

    var body = try manager.navigate(allocator, root, "first", .java, .{
        .operation = .hover,
        .path = "src/Service.java",
        .content = "class Service { void run() {} }\n",
        .position = protocol.Position{ .line = 0, .character = 20 },
    });
    defer allocator.free(body);
    for (0..5000) |_| {
        if (std.mem.indexOf(u8, body, "manager hover response") != null) break;
        allocator.free(body);
        tick();
        body = try manager.navigate(allocator, root, "first", .java, .{
            .operation = .hover,
            .path = "src/Service.java",
            .content = "class Service { void run() {} }\n",
            .position = protocol.Position{ .line = 0, .character = 20 },
        });
    }
    try std.testing.expect(std.mem.indexOf(u8, body, "manager hover response") != null);
}

fn waitReady(manager: *subject.Manager, root: []const u8, revision: []const u8) !void {
    _ = try manager.status(root, revision, .java, true);
    for (0..5000) |_| {
        const status = try manager.status(root, revision, .java, false);
        if (status.state == .ready) return;
        if (status.state == .unavailable) return error.MockLanguageServerUnavailable;
        tick();
        _ = try manager.status(root, revision, .java, true);
    }
    return error.MockLanguageServerTimeout;
}

test "external source tokens expire and do not cross revisions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeMockServer(&tmp);
    const executable = try executablePath(allocator, &tmp);
    defer allocator.free(executable);
    const root = std.fs.path.dirname(executable).?;
    var manager = subject.Manager.init(allocator, io);
    manager.program_override = executable;
    manager.source_token_lifetime_ms = 500;
    defer manager.deinit();
    try waitReady(&manager, root, "first");

    const request: subject.Request = .{
        .operation = .definition,
        .path = "Service.java",
        .content = "class Service {}",
        .position = .{ .line = 0, .character = 6 },
    };
    const Reply = struct {
        state: subject.State,
        locations: []subject.Target,
    };
    var token: [32]u8 = undefined;
    for (0..5000) |_| {
        const json = try manager.navigate(allocator, root, "first", .java, request);
        defer allocator.free(json);
        const result = try std.json.parseFromSlice(Reply, allocator, json, .{ .ignore_unknown_fields = true });
        defer result.deinit();
        if (result.value.state == .warming_up) {
            tick();
            continue;
        }
        try std.testing.expectEqual(subject.State.ready, result.value.state);
        try std.testing.expectEqual(@as(usize, 1), result.value.locations.len);
        @memcpy(&token, result.value.locations[0].token.?);
        break;
    } else return error.MockLanguageServerTimeout;

    const outside = (try manager.external(allocator, root, "first", &token)).?;
    defer allocator.free(outside.uri);
    defer allocator.free(outside.path);
    defer if (outside.base) |value| allocator.free(value);
    defer if (outside.content) |value| allocator.free(value);
    try std.testing.expectEqualStrings("class Library {}", outside.content.?);
    try std.testing.expect(try manager.external(allocator, root, "other", &token) == null);
    try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(520), .clock = .awake }, io);
    try std.testing.expect(try manager.external(allocator, root, "first", &token) == null);
    try waitReady(&manager, root, "second");
    try std.testing.expectEqual(subject.State.idle, (try manager.status(root, "first", .java, false)).state);
}

test "language server session limit retires the least recently used idle checkout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeMockServer(&tmp);
    const executable = try executablePath(allocator, &tmp);
    defer allocator.free(executable);
    const root = std.fs.path.dirname(executable).?;
    var manager = subject.Manager.init(allocator, io);
    manager.program_override = executable;
    defer manager.deinit();
    var roots: [subject.max_sessions + 1][]u8 = undefined;
    var count: usize = 0;
    defer for (roots[0..count]) |owned| allocator.free(owned);
    for (&roots, 0..) |*entry, index| {
        const name = try std.fmt.allocPrint(allocator, "checkout-{d}", .{index});
        defer allocator.free(name);
        try tmp.dir.createDir(io, name, .default_dir);
        entry.* = try std.fs.path.join(allocator, &.{ root, name });
        count += 1;
        if (index == subject.max_sessions) {
            try std.testing.expectEqual(subject.State.ready, (try manager.status(roots[0], "first", .java, false)).state);
        }
        try waitReady(&manager, entry.*, "first");
    }
    try std.testing.expectEqual(subject.State.idle, (try manager.status(roots[1], "first", .java, false)).state);
    try std.testing.expectEqual(subject.State.ready, (try manager.status(roots[0], "first", .java, false)).state);
}
