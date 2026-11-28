const std = @import("std");

pub const PathError = error{MissingHome} || std.mem.Allocator.Error;

pub fn isHomeRelative(input: []const u8) bool {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, input, "~") or
        std.mem.startsWith(u8, input, "~/") or
        std.mem.startsWith(u8, input, "~\\");
}

pub fn expandHomePath(
    allocator: std.mem.Allocator,
    input: []const u8,
) (std.mem.Allocator.Error || PathError)![]const u8 {
    if (!isHomeRelative(input)) {
        return input;
    }
    std.debug.assert(input.len >= 1);
    std.debug.assert(input.len <= std.math.maxInt(u32));

    const home = try getHome(allocator);
    std.debug.assert(home.len <= std.math.maxInt(u32));
    if (input.len == 1) {
        return home;
    }

    const buffer = allocator.alloc(u8, home.len + input.len - 1) catch |err| {
        allocator.free(home);
        return err;
    };
    std.debug.assert(buffer.len == home.len + input.len - 1);
    std.debug.assert(buffer.len >= home.len);
    std.mem.copyForwards(u8, buffer[0..home.len], home);
    std.mem.copyForwards(u8, buffer[home.len..], input[1..]);
    allocator.free(home);

    return buffer;
}

pub fn hasParentDirectory(input: []const u8) bool {
    const index = std.mem.lastIndexOfAny(u8, input, "/\\");
    std.debug.assert(index == null or index.? < input.len);
    return index != null;
}

pub fn parentDirectory(input: []const u8) ?[]const u8 {
    std.debug.assert(input.len <= std.math.maxInt(u32));
    const index = std.mem.lastIndexOfAny(u8, input, "/\\") orelse return null;
    std.debug.assert(index < input.len);
    if (index == 0) return null;
    return input[0..index];
}

pub fn getHome(allocator: std.mem.Allocator) PathError![]const u8 {
    const home = std.c.getenv("HOME");
    if (home) |value| {
        const result = try allocator.dupe(u8, std.mem.span(value));
        std.debug.assert(result.len == std.mem.span(value).len);
        return result;
    }

    const profile = std.c.getenv("USERPROFILE");
    if (profile) |value| {
        const result = try allocator.dupe(u8, std.mem.span(value));
        std.debug.assert(result.len == std.mem.span(value).len);
        return result;
    }

    return error.MissingHome;
}
