const std = @import("std");

pub const max_message_bytes = 8 * 1024 * 1024;
pub const max_header_bytes = 4096;
pub const max_locations = 100;
pub const max_hover_bytes = 64 * 1024;

pub fn writeFrame(writer: *std.Io.Writer, body: []const u8) !void {
    if (body.len == 0 or body.len > max_message_bytes) return error.InvalidLspFrame;
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
}

pub fn contentLength(header: []const u8) !usize {
    if (header.len > max_header_bytes or !std.mem.endsWith(u8, header, "\r\n\r\n")) return error.InvalidLspFrame;
    var lines = std.mem.splitSequence(u8, header[0 .. header.len - 4], "\r\n");
    var length: ?usize = null;
    while (lines.next()) |line| {
        const separator = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidLspFrame;
        if (!std.ascii.eqlIgnoreCase(line[0..separator], "Content-Length")) continue;
        if (length != null) return error.InvalidLspFrame;
        const digits = std.mem.trim(u8, line[separator + 1 ..], " \t");
        for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidLspFrame;
        length = std.fmt.parseUnsigned(usize, digits, 10) catch return error.InvalidLspFrame;
    }
    const result = length orelse return error.InvalidLspFrame;
    if (result == 0 or result > max_message_bytes) return error.InvalidLspFrame;
    return result;
}

pub fn requestAlloc(allocator: std.mem.Allocator, id: u32, method: []const u8, params: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{});
}

pub fn notificationAlloc(allocator: std.mem.Allocator, method: []const u8, params: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .method = method, .params = params }, .{});
}

pub const Position = struct {
    line: u32,
    character: u32,
};

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const Hover = struct {
    markdown: []const u8,
    range: ?Range,
};

pub fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn string(value: std.json.Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn index(value: std.json.Value) ?u32 {
    if (value != .integer or value.integer < 0 or value.integer >= std.math.maxInt(u32)) return null;
    return @intCast(value.integer);
}

fn position(value: std.json.Value) ?Position {
    return .{
        .line = index(field(value, "line") orelse return null) orelse return null,
        .character = index(field(value, "character") orelse return null) orelse return null,
    };
}

fn range(value: std.json.Value) ?Range {
    const start = position(field(value, "start") orelse return null) orelse return null;
    const end = position(field(value, "end") orelse return null) orelse return null;
    if (end.line < start.line or (end.line == start.line and end.character < start.character)) return null;
    return .{ .start = start, .end = end };
}

fn location(value: std.json.Value) ?Location {
    const uri = string(field(value, "uri") orelse field(value, "targetUri") orelse return null) orelse return null;
    const span = range(field(value, "range") orelse field(value, "targetSelectionRange") orelse return null) orelse return null;
    if (uri.len == 0 or uri.len > 8192) return null;
    return .{ .uri = uri, .range = span };
}

pub fn readLocations(value: std.json.Value, buffer: *[max_locations]Location) ![]const Location {
    if (value == .null) return buffer[0..0];
    if (value != .array) {
        buffer[0] = location(value) orelse return error.InvalidLspLocation;
        return buffer[0..1];
    }
    var count: usize = 0;
    for (value.array.items[0..@min(value.array.items.len, buffer.len)]) |item| {
        buffer[count] = location(item) orelse continue;
        count += 1;
    }
    return buffer[0..count];
}

fn addHover(writer: *std.Io.Writer, value: std.json.Value) !void {
    if (value == .string) {
        try writer.writeAll(value.string[0..@min(value.string.len, max_hover_bytes)]);
        return;
    }
    const contents = string(field(value, "value") orelse return) orelse return;
    if (field(value, "language")) |language_value| {
        const language = string(language_value) orelse return;
        try writer.print("\x60\x60\x60{s}\n{s}\n\x60\x60\x60", .{ language[0..@min(32, language.len)], contents[0..@min(contents.len, max_hover_bytes)] });
        return;
    }
    try writer.writeAll(contents[0..@min(contents.len, max_hover_bytes)]);
}

pub fn readHover(value: std.json.Value, buffer: *[max_hover_bytes]u8) Hover {
    var writer: std.Io.Writer = .fixed(buffer);
    if (field(value, "contents")) |contents| {
        if (contents == .array) {
            for (contents.array.items[0..@min(100, contents.array.items.len)], 0..) |item, i| {
                if (i > 0) writer.writeAll("\n\n") catch break;
                addHover(&writer, item) catch break;
            }
        } else {
            addHover(&writer, contents) catch {};
        }
    }
    var markdown = writer.buffered();
    for (0..@min(4, markdown.len)) |_| {
        if (std.unicode.utf8ValidateSlice(markdown)) break;
        markdown = markdown[0 .. markdown.len - 1];
    }
    return .{ .markdown = markdown, .range = if (field(value, "range")) |item| range(item) else null };
}
