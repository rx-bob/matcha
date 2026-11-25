const std = @import("std");

const errors = @import("../errors.zig");
pub const path = @import("../path.zig");

pub const default_host: []const u8 = "0.0.0.0";
pub const default_port: u16 = 27004;
pub const default_interval_seconds: u32 = 5;

pub const ExitCode = enum(u8) {
    ok = 0,
    usage = 1,
    failure = 2,
};

pub const ServeOptions = struct {
    directory: []const u8,
    directory_set: bool = false,
    host: []const u8 = default_host,
    port: u16 = default_port,
    interval_seconds: u32 = default_interval_seconds,
};

pub const ServeOptionsResult = union(enum) {
    ok: ServeOptions,
    err: errors.CliError,
};

pub const ParseError = error{
    InvalidPort,
    InvalidInterval,
};

pub fn parsePort(text: []const u8) ParseError!u16 {
    if (text.len == 0) return ParseError.InvalidPort;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return ParseError.InvalidPort;
    }
    const value = std.fmt.parseInt(u16, text, 10) catch return ParseError.InvalidPort;
    if (value == 0) return ParseError.InvalidPort;
    return value;
}

pub fn parseInterval(text: []const u8) ParseError!u32 {
    if (text.len == 0) return ParseError.InvalidInterval;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return ParseError.InvalidInterval;
    }
    const value = std.fmt.parseInt(u32, text, 10) catch return ParseError.InvalidInterval;
    if (value == 0) return ParseError.InvalidInterval;
    return value;
}

pub fn parseServeOptions(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) ServeOptionsResult {
    var directory: []const u8 = "";
    var directory_set = false;
    var host: []const u8 = default_host;
    var port: u16 = default_port;
    var interval_seconds: u32 = default_interval_seconds;

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--host")) {
            index += 1;
            const value = readFlagValue(args, index) orelse
                return .{ .err = .{ .missing_value = arg } };
            host = value;
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--host=")) {
            host = arg["--host=".len..];
            continue;
        }

        if (std.mem.eql(u8, arg, "--port")) {
            index += 1;
            const value = readFlagValue(args, index) orelse
                return .{ .err = .{ .missing_value = arg } };
            port = parsePort(value) catch
                return .{ .err = .{ .invalid_port = value } };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--port=")) {
            const value = arg["--port=".len..];
            port = parsePort(value) catch
                return .{ .err = .{ .invalid_port = value } };
            continue;
        }

        if (std.mem.eql(u8, arg, "--interval")) {
            index += 1;
            const value = readFlagValue(args, index) orelse
                return .{ .err = .{ .missing_value = arg } };
            interval_seconds = parseInterval(value) catch
                return .{ .err = .{ .invalid_interval = value } };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--interval=")) {
            const value = arg["--interval=".len..];
            interval_seconds = parseInterval(value) catch
                return .{ .err = .{ .invalid_interval = value } };
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--")) {
            return .{ .err = .{ .unknown_option = arg } };
        }

        if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            return .{ .err = .{ .unknown_option = arg } };
        }

        if (!directory_set) {
            directory = arg;
            directory_set = true;
            continue;
        }

        return .{ .err = .{ .extra_arguments = arg } };
    }

    if (directory_set) {
        const expanded = path.expandHomePath(allocator, directory) catch |err| switch (err) {
            error.MissingHome => return .{ .err = .{ .missing_home = directory } },
            else => return .{ .err = .{ .path_error = directory } },
        };
        const normalized = if (expanded.ptr == directory.ptr)
            allocator.dupe(u8, expanded) catch return .{ .err = .{ .path_error = directory } }
        else
            expanded;

        return .{ .ok = .{
            .directory = normalized,
            .directory_set = true,
            .host = host,
            .port = port,
            .interval_seconds = interval_seconds,
        } };
    }

    return .{ .ok = .{
        .directory = "",
        .directory_set = false,
        .host = host,
        .port = port,
        .interval_seconds = interval_seconds,
    } };
}

fn readFlagValue(args: []const []const u8, index: usize) ?[]const u8 {
    if (index >= args.len or std.mem.startsWith(u8, args[index], "-")) {
        return null;
    }
    return args[index];
}

pub fn validateDirectory(io: std.Io, directory: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, directory, .{}) catch return false;
    return stat.kind == .directory;
}
