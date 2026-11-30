const std = @import("std");
const subject = @import("../../src/lsp/lsp_client.zig");
const protocol = @import("../../src/lsp/lsp_protocol.zig");
const manager = @import("../../src/lsp/lsp_manager.zig");

fn executablePath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}/mock-lsp", .{ cwd, tmp.sub_path });
}

fn rootPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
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
        \\        result = {"contents": {"kind": "markdown", "value": "mock hover response"}}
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

test "stdio client initializes, opens document, and returns mock hover" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeMockServer(&tmp);
    const executable = try executablePath(allocator, &tmp);
    defer allocator.free(executable);
    const root = try rootPath(allocator, &tmp);
    defer allocator.free(root);
    const uri = try manager.uriAlloc(allocator, root);
    defer allocator.free(uri);

    var client = try subject.Client.start(allocator, std.testing.io, &.{executable}, root, uri);
    defer client.deinit(allocator, std.testing.io);
    const deadline = subject.deadlineAfter(std.testing.io, 5000);
    try client.didOpen(allocator, std.testing.io, deadline, "file:///Order.java", "java", "class Order {}\n");
    const response = try client.request(allocator, std.testing.io, deadline, "textDocument/hover", .{
        .textDocument = .{ .uri = "file:///Order.java" },
        .position = protocol.Position{ .line = 0, .character = 6 },
    });
    defer response.deinit();
    const result = protocol.field(response.value, "result").?;
    const contents = protocol.field(result, "contents").?;
    const value = protocol.field(contents, "value").?;
    try std.testing.expectEqualStrings("mock hover response", value.string);
    try std.testing.expectEqual(@as(usize, 1), client.opened.count());
}
