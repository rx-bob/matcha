const std = @import("std");
const protocol = @import("../../src/lsp/lsp_protocol.zig");

test "LSP frame length accepts extra headers and rejects ambiguous framing" {
    var bytes: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try protocol.writeFrame(&writer, "{}");
    try std.testing.expectEqualStrings("Content-Length: 2\r\n\r\n{}", writer.buffered());
    try std.testing.expectEqual(@as(usize, 2), try protocol.contentLength("Content-Type: application/vscode-jsonrpc\r\nContent-Length: 2\r\n\r\n"));
    try std.testing.expectError(error.InvalidLspFrame, protocol.contentLength("Content-Length: 0\r\n\r\n"));
    try std.testing.expectError(error.InvalidLspFrame, protocol.contentLength("Content-Length: 2\r\nContent-Length: 2\r\n\r\n"));
    try std.testing.expectError(error.InvalidLspFrame, protocol.contentLength("Content-Length: 9999999999999999999999\r\n\r\n"));
}

test "LSP locations normalize definition links and hover preserves markdown" {
    const allocator = std.testing.allocator;
    const range = "{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":2,\"character\":3}}";
    const reply = try std.json.parseFromSlice(std.json.Value, allocator, "[{\"uri\":\"file:///Order.java\",\"range\":" ++ range ++
        "},{\"targetUri\":\"jdt://Object\",\"targetSelectionRange\":" ++ range ++ "}]", .{});
    defer reply.deinit();
    var locations: [protocol.max_locations]protocol.Location = undefined;
    const entries = try protocol.readLocations(reply.value, &locations);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("file:///Order.java", entries[0].uri);
    try std.testing.expectEqualStrings("jdt://Object", entries[1].uri);
    try std.testing.expectEqual(@as(u32, 2), entries[1].range.start.character);
    try std.testing.expectEqual(@as(usize, 0), (try protocol.readLocations(.null, &locations)).len);
    const hover = try std.json.parseFromSlice(std.json.Value, allocator, "{\"contents\":[{\"language\":\"java\",\"value\":\"void update()\"},\"Updates record.\"]}", .{});
    defer hover.deinit();
    var markdown: [protocol.max_hover_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("\x60\x60\x60java\nvoid update()\n\x60\x60\x60\n\nUpdates record.", protocol.readHover(hover.value, &markdown).markdown);
}
