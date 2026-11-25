const std = @import("std");

pub const PathError = error{MissingHome} || std.mem.Allocator.Error;

pub fn isHomeRelative(input: []const u8) bool {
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

    const home = try getHome(allocator);
    if (input.len == 1) {
        return home;
    }

    const buffer = allocator.alloc(u8, home.len + input.len - 1) catch |err| {
        allocator.free(home);
        return err;
    };
    std.mem.copyForwards(u8, buffer[0..home.len], home);
    std.mem.copyForwards(u8, buffer[home.len..], input[1..]);
    allocator.free(home);

    return buffer;
}

pub fn hasParentDirectory(input: []const u8) bool {
    return std.mem.lastIndexOfAny(u8, input, "/\\") != null;
}

pub fn parentDirectory(input: []const u8) ?[]const u8 {
    const index = std.mem.lastIndexOfAny(u8, input, "/\\") orelse return null;
    if (index == 0) return null;
    return input[0..index];
}

pub fn getHome(allocator: std.mem.Allocator) PathError![]const u8 {
    const home = std.c.getenv("HOME");
    if (home) |value| {
        return allocator.dupe(u8, std.mem.span(value));
    }

    const profile = std.c.getenv("USERPROFILE");
    if (profile) |value| {
        return allocator.dupe(u8, std.mem.span(value));
    }

    return error.MissingHome;
}
