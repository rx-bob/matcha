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

pub const route_prefix: []const u8 = "/artifacts/";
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
    std.debug.assert(rel_path.len <= std.math.maxInt(u32));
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
    std.debug.assert(out.items.len >= rel_path.len);
    return out.toOwnedSlice(allocator);
}

fn hexDigitsNibble(nibble: u8) u8 {
    const index = nibble & 0x0f;
    std.debug.assert(index < hex_digits.len);
    return hex_digits[index];
}

pub fn writeArtifactUrl(
    writer: *std.Io.Writer,
    rel_path: []const u8,
) std.Io.Writer.Error!void {
    std.debug.assert(rel_path.len <= std.math.maxInt(u32));
    std.debug.assert(route_prefix.len > 0);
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

pub fn percentDecode(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) RouteError![]u8 {
    std.debug.assert(encoded.len <= std.math.maxInt(u32));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        std.debug.assert(i < encoded.len);
        const byte = encoded[i];
        if (byte == 0) return error.NulByte;
        if (byte == '%') {
            if (i + 2 >= encoded.len) return error.MalformedEncoding;
            const hi = hexValue(encoded[i + 1]) orelse return error.MalformedEncoding;
            const lo = hexValue(encoded[i + 2]) orelse return error.MalformedEncoding;
            std.debug.assert(hi <= 0x0f);
            std.debug.assert(lo <= 0x0f);
            const decoded: u8 = @intCast((hi << 4) | lo);
            if (decoded == 0) return error.NulByte;
            try out.append(allocator, decoded);
            i += 2;
        } else {
            try out.append(allocator, byte);
        }
    }
    std.debug.assert(out.items.len <= encoded.len);
    return out.toOwnedSlice(allocator);
}

pub fn validateRelativePath(decoded: []const u8) RouteError!void {
    if (decoded.len == 0) return error.MalformedEncoding;
    std.debug.assert(decoded.len > 0);
    if (decoded[0] == '/') return error.AbsolutePath;
    if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.NulByte;
    if (std.mem.indexOfScalar(u8, decoded, '\\') != null) return error.PlatformSeparator;
    var it = std.mem.splitScalar(u8, decoded, '/');
    while (it.next()) |segment| {
        std.debug.assert(segment.len <= decoded.len);
        if (segment.len == 0) return error.EmptySegment;
        if (std.mem.eql(u8, segment, "..")) return error.ParentTraversal;
    }
}

pub fn parseArtifactRoute(
    allocator: std.mem.Allocator,
    request_path: []const u8,
) RouteError![]u8 {
    if (!std.mem.startsWith(u8, request_path, route_prefix)) return error.MalformedEncoding;
    std.debug.assert(request_path.len >= route_prefix.len);
    std.debug.assert(route_prefix.len > 0);
    const encoded = request_path[route_prefix.len..];
    if (encoded.len == 0) return error.MalformedEncoding;
    const decoded = try percentDecode(allocator, encoded);
    errdefer allocator.free(decoded);
    std.debug.assert(decoded.len <= request_path.len);
    try validateRelativePath(decoded);
    return decoded;
}

pub fn artifactUrl(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
) ![]u8 {
    std.debug.assert(rel_path.len <= std.math.maxInt(u32));
    std.debug.assert(route_prefix.len > 0);
    const encoded = try encodeArtifactPath(allocator, rel_path);
    defer allocator.free(encoded);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, route_prefix);
    try out.appendSlice(allocator, encoded);
    std.debug.assert(out.items.len >= route_prefix.len);
    return out.toOwnedSlice(allocator);
}

pub fn openRelativeRegularFile(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) !std.Io.File {
    try validateRelativePath(path);
    if (!std.unicode.utf8ValidateSlice(path)) return error.MalformedEncoding;
    if (!std.fs.path.isAbsolute(root)) return error.InvalidCheckoutRoot;
    if (std.mem.indexOfScalar(u8, root, 0) != null) return error.NulByte;
    var parent = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer parent.close(io);
    var components = std.mem.splitScalar(u8, path, '/');
    var leaf = components.next().?;
    while (components.next()) |component| {
        const next = try parent.openDir(io, leaf, .{ .follow_symlinks = false });
        parent.close(io);
        parent = next;
        leaf = component;
    }
    const name = try allocator.dupeSentinel(u8, leaf, 0);
    defer allocator.free(name);
    const fd = std.c.openat(parent.handle, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true });
    if (fd < 0) return error.FileNotFound;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.FileNotFound;

    return file;
}
