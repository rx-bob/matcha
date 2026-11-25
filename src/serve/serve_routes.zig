const std = @import("std");

pub const RouteError = error{
    MalformedEncoding,
    NulByte,
    AbsolutePath,
    ParentTraversal,
    PlatformSeparator,
    EmptySegment,
    OutOfMemory,
};

const route_prefix: []const u8 = "/artifacts/";
const hex_digits: []const u8 = "0123456789ABCDEF";

fn isUnreserved(byte: u8) bool {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => true,
        else => false,
    };
}

fn hexValue(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'A'...'F' => byte - 'A' + 10,
        'a'...'f' => byte - 'a' + 10,
        else => null,
    };
}

pub fn encodeArtifactPath(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (rel_path) |byte| {
        if (isUnreserved(byte) or byte == '/') {
            try out.append(allocator, byte);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hexDigitsNibble(byte >> 4));
            try out.append(allocator, hexDigitsNibble(byte));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn hexDigitsNibble(nibble: u8) u8 {
    return hex_digits[nibble & 0x0f];
}

pub fn writeArtifactUrl(
    writer: *std.Io.Writer,
    rel_path: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll(route_prefix);
    for (rel_path) |byte| {
        if (isUnreserved(byte) or byte == '/') {
            try writer.writeByte(byte);
        } else {
            try writer.writeByte('%');
            try writer.writeByte(hexDigitsNibble(byte >> 4));
            try writer.writeByte(hexDigitsNibble(byte));
        }
    }
}

fn percentDecode(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) RouteError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        const byte = encoded[i];
        if (byte == 0) return error.NulByte;
        if (byte == '%') {
            if (i + 2 >= encoded.len) return error.MalformedEncoding;
            const hi = hexValue(encoded[i + 1]) orelse return error.MalformedEncoding;
            const lo = hexValue(encoded[i + 2]) orelse return error.MalformedEncoding;
            const decoded: u8 = @intCast((hi << 4) | lo);
            if (decoded == 0) return error.NulByte;
            try out.append(allocator, decoded);
            i += 2;
        } else {
            try out.append(allocator, byte);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn validateRelativePath(decoded: []const u8) RouteError!void {
    if (decoded.len == 0) return error.MalformedEncoding;
    if (decoded[0] == '/') return error.AbsolutePath;
    if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.NulByte;
    if (std.mem.indexOfScalar(u8, decoded, '\\') != null) return error.PlatformSeparator;
    var it = std.mem.splitScalar(u8, decoded, '/');
    while (it.next()) |segment| {
        if (segment.len == 0) return error.EmptySegment;
        if (std.mem.eql(u8, segment, "..")) return error.ParentTraversal;
    }
}

pub fn parseArtifactRoute(
    allocator: std.mem.Allocator,
    request_path: []const u8,
) RouteError![]u8 {
    if (!std.mem.startsWith(u8, request_path, route_prefix)) return error.MalformedEncoding;
    const encoded = request_path[route_prefix.len..];
    if (encoded.len == 0) return error.MalformedEncoding;
    const decoded = try percentDecode(allocator, encoded);
    errdefer allocator.free(decoded);
    try validateRelativePath(decoded);
    return decoded;
}

pub fn artifactUrl(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
) ![]u8 {
    const encoded = try encodeArtifactPath(allocator, rel_path);
    defer allocator.free(encoded);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, route_prefix);
    try out.appendSlice(allocator, encoded);
    return out.toOwnedSlice(allocator);
}

test "encodeArtifactPath preserves unreserved characters and slashes" {
    const allocator = std.testing.allocator;
    const encoded = try encodeArtifactPath(allocator, "proj/plan-1.html");
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("proj/plan-1.html", encoded);
}

test "encodeArtifactPath encodes spaces and special characters" {
    const allocator = std.testing.allocator;
    const encoded = try encodeArtifactPath(allocator, "a b&c.html");
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("a%20b%26c.html", encoded);
}

test "encodeArtifactPath encodes unicode as utf8 percent bytes" {
    const allocator = std.testing.allocator;
    const encoded = try encodeArtifactPath(allocator, "café/map.html");
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("caf%C3%A9/map.html", encoded);
}

test "encodeArtifactPath encodes every non-unreserved byte" {
    const allocator = std.testing.allocator;
    const encoded = try encodeArtifactPath(allocator, "a@b.html");
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("a%40b.html", encoded);
}

test "percentDecode round trips encoded paths" {
    const allocator = std.testing.allocator;
    const encoded = "caf%C3%A9/a%20b.html";
    const decoded = try percentDecode(allocator, encoded);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("café/a b.html", decoded);
}

test "percentDecode rejects truncated percent sequence" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MalformedEncoding, percentDecode(allocator, "a%2"));
    try std.testing.expectError(error.MalformedEncoding, percentDecode(allocator, "a%"));
}

test "percentDecode rejects non-hex percent sequence" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MalformedEncoding, percentDecode(allocator, "a%ZZb"));
}

test "percentDecode rejects literal nul bytes" {
    const allocator = std.testing.allocator;
    const input = "a\x00b";
    try std.testing.expectError(error.NulByte, percentDecode(allocator, input));
}

test "percentDecode rejects encoded nul bytes" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.NulByte, percentDecode(allocator, "a%00b"));
}

test "percentDecode decodes exactly once (no double decode)" {
    const allocator = std.testing.allocator;
    const decoded = try percentDecode(allocator, "%252e");
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("%2e", decoded);
}

test "validateRelativePath accepts simple nested paths" {
    try validateRelativePath("proj/sub/plan.html");
    try validateRelativePath("a/plan.html");
    try validateRelativePath("plan.html");
}

test "validateRelativePath rejects absolute paths" {
    try std.testing.expectError(error.AbsolutePath, validateRelativePath("/etc/passwd"));
}

test "validateRelativePath rejects parent traversal" {
    try std.testing.expectError(error.ParentTraversal, validateRelativePath("../plan.html"));
    try std.testing.expectError(error.ParentTraversal, validateRelativePath("a/../../b.html"));
    try std.testing.expectError(error.ParentTraversal, validateRelativePath("a/b/.."));
}

test "validateRelativePath rejects backslashes" {
    try std.testing.expectError(error.PlatformSeparator, validateRelativePath("a\\b.html"));
}

test "validateRelativePath rejects empty segments" {
    try std.testing.expectError(error.EmptySegment, validateRelativePath("a//b.html"));
}

test "validateRelativePath rejects empty path" {
    try std.testing.expectError(error.MalformedEncoding, validateRelativePath(""));
}

test "validateRelativePath rejects nul bytes" {
    try std.testing.expectError(error.NulByte, validateRelativePath("a\x00b"));
}

test "parseArtifactRoute round trips nested spaced unicode paths" {
    const allocator = std.testing.allocator;
    const rel_path = "café/sub/a b.html";
    const url = try artifactUrl(allocator, rel_path);
    defer allocator.free(url);
    const parsed = try parseArtifactRoute(allocator, url);
    defer allocator.free(parsed);
    try std.testing.expectEqualStrings(rel_path, parsed);
}

test "parseArtifactRoute rejects missing prefix" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.MalformedEncoding,
        parseArtifactRoute(allocator, "/files/foo.html"),
    );
}

test "parseArtifactRoute rejects empty artifact id" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.MalformedEncoding,
        parseArtifactRoute(allocator, "/artifacts/"),
    );
}

test "parseArtifactRoute rejects parent traversal" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.ParentTraversal,
        parseArtifactRoute(allocator, "/artifacts/../secret.html"),
    );
    try std.testing.expectError(
        error.ParentTraversal,
        parseArtifactRoute(allocator, "/artifacts/a/../../../etc/passwd"),
    );
}

test "parseArtifactRoute rejects double-encoded traversal" {
    const allocator = std.testing.allocator;
    const parsed = try parseArtifactRoute(allocator, "/artifacts/%252e%252e/x.html");
    defer allocator.free(parsed);
    try std.testing.expectEqualStrings("%2e%2e/x.html", parsed);
}

test "parseArtifactRoute rejects absolute paths after decode" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.AbsolutePath,
        parseArtifactRoute(allocator, "/artifacts/%2fetc%2fpasswd"),
    );
}

test "parseArtifactRoute rejects malformed encoding" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.MalformedEncoding,
        parseArtifactRoute(allocator, "/artifacts/a%2"),
    );
    try std.testing.expectError(
        error.MalformedEncoding,
        parseArtifactRoute(allocator, "/artifacts/a%ZZb"),
    );
}

test "parseArtifactRoute rejects platform separator variants" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.PlatformSeparator,
        parseArtifactRoute(allocator, "/artifacts/a%5cb.html"),
    );
}

test "artifactUrl is deterministic across calls" {
    const allocator = std.testing.allocator;
    const rel_path = "proj/a b/plan.html";
    const url1 = try artifactUrl(allocator, rel_path);
    defer allocator.free(url1);
    const url2 = try artifactUrl(allocator, rel_path);
    defer allocator.free(url2);
    try std.testing.expectEqualStrings(url1, url2);
    try std.testing.expectEqualStrings("/artifacts/proj/a%20b/plan.html", url1);
}

test "artifactUrl unchanged across identical relative paths" {
    const allocator = std.testing.allocator;
    const rel_path = "proj/plan.html";
    const url1 = try artifactUrl(allocator, rel_path);
    defer allocator.free(url1);
    const url2 = try artifactUrl(allocator, rel_path);
    defer allocator.free(url2);
    try std.testing.expectEqualStrings(url1, url2);
}

test "writeArtifactUrl streams the same bytes as artifactUrl" {
    const allocator = std.testing.allocator;
    const rel_path = "café/a b.html";
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeArtifactUrl(&writer, rel_path);
    const streamed = buffer[0..writer.end];
    const allocated = try artifactUrl(allocator, rel_path);
    defer allocator.free(allocated);
    try std.testing.expectEqualStrings(allocated, streamed);
}

test "writeArtifactUrl never emits json-special bytes" {
    const rel_path = "\"\\x\x00y.html";
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeArtifactUrl(&writer, rel_path);
    const streamed = buffer[0..writer.end];
    try std.testing.expect(std.mem.indexOfScalar(u8, streamed, '"') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, streamed, '\\') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, streamed, 0) == null);
    try std.testing.expect(std.mem.startsWith(u8, streamed, route_prefix));
}
