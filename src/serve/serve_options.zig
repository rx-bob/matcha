const std = @import("std");

pub const errors = @import("../errors.zig");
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
    nav_cache_root: ?[]const u8 = null,
    on_listening_context: ?*anyopaque = null,
    on_listening: ?*const fn (?*anyopaque, u16) anyerror!void = null,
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
    std.debug.assert(text.len > 0);
    for (text) |byte| {
        if (byte < '0' or byte > '9') return ParseError.InvalidPort;
    }
    const value = std.fmt.parseInt(u16, text, 10) catch return ParseError.InvalidPort;
    if (value == 0) return ParseError.InvalidPort;
    std.debug.assert(value > 0);
    return value;
}

pub fn parseInterval(text: []const u8) ParseError!u32 {
    if (text.len == 0) return ParseError.InvalidInterval;
    std.debug.assert(text.len > 0);
    for (text) |byte| {
        if (byte < '0' or byte > '9') return ParseError.InvalidInterval;
    }
    const value = std.fmt.parseInt(u32, text, 10) catch return ParseError.InvalidInterval;
    if (value == 0) return ParseError.InvalidInterval;
    std.debug.assert(value > 0);
    return value;
}

const ArgResult = union(enum) {
    no_match,
    matched,
    err: errors.CliError,
};

pub fn parseServeOptions(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) ServeOptionsResult {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    var directory: []const u8 = "";
    var directory_set = false;
    var host: []const u8 = default_host;
    var port: u16 = default_port;
    var interval_seconds: u32 = default_interval_seconds;

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        std.debug.assert(arg.len <= std.math.maxInt(u32));

        switch (dispatchServeArg(args, &index, &host, &port, &interval_seconds)) {
            .matched => continue,
            .err => |err| return .{ .err = err },
            .no_match => {},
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

    return finishServeOptions(
        allocator,
        directory,
        directory_set,
        host,
        port,
        interval_seconds,
    );
}

fn dispatchServeArg(
    args: []const []const u8,
    index: *usize,
    host: *[]const u8,
    port: *u16,
    interval_seconds: *u32,
) ArgResult {
    std.debug.assert(index.* < args.len);
    switch (applyHostArg(args, index, host)) {
        .no_match => {},
        else => |result| return result,
    }
    std.debug.assert(index.* < args.len);
    switch (applyPortArg(args, index, port)) {
        .no_match => {},
        else => |result| return result,
    }
    std.debug.assert(index.* < args.len);
    switch (applyIntervalArg(args, index, interval_seconds)) {
        .no_match => {},
        else => |result| return result,
    }
    return .no_match;
}

fn applyHostArg(args: []const []const u8, index: *usize, host: *[]const u8) ArgResult {
    std.debug.assert(index.* < args.len);
    std.debug.assert(args.len <= std.math.maxInt(u32));
    const arg = args[index.*];

    if (std.mem.eql(u8, arg, "--host")) {
        index.* += 1;
        const value = readFlagValue(args, index.*) orelse
            return .{ .err = .{ .missing_value = arg } };
        host.* = value;
        return .matched;
    }

    if (std.mem.startsWith(u8, arg, "--host=")) {
        host.* = arg["--host=".len..];
        std.debug.assert(host.*.len < arg.len);
        return .matched;
    }

    return .no_match;
}

fn applyPortArg(args: []const []const u8, index: *usize, port: *u16) ArgResult {
    std.debug.assert(index.* < args.len);
    std.debug.assert(args.len <= std.math.maxInt(u32));
    const arg = args[index.*];

    if (std.mem.eql(u8, arg, "--port")) {
        index.* += 1;
        const value = readFlagValue(args, index.*) orelse
            return .{ .err = .{ .missing_value = arg } };
        port.* = parsePort(value) catch
            return .{ .err = .{ .invalid_port = value } };
        std.debug.assert(port.* > 0);
        return .matched;
    }

    if (std.mem.startsWith(u8, arg, "--port=")) {
        const value = arg["--port=".len..];
        port.* = parsePort(value) catch
            return .{ .err = .{ .invalid_port = value } };
        std.debug.assert(port.* > 0);
        return .matched;
    }

    return .no_match;
}

fn applyIntervalArg(args: []const []const u8, index: *usize, interval_seconds: *u32) ArgResult {
    std.debug.assert(index.* < args.len);
    std.debug.assert(args.len <= std.math.maxInt(u32));
    const arg = args[index.*];

    if (std.mem.eql(u8, arg, "--interval")) {
        index.* += 1;
        const value = readFlagValue(args, index.*) orelse
            return .{ .err = .{ .missing_value = arg } };
        interval_seconds.* = parseInterval(value) catch
            return .{ .err = .{ .invalid_interval = value } };
        std.debug.assert(interval_seconds.* > 0);
        return .matched;
    }

    if (std.mem.startsWith(u8, arg, "--interval=")) {
        const value = arg["--interval=".len..];
        interval_seconds.* = parseInterval(value) catch
            return .{ .err = .{ .invalid_interval = value } };
        std.debug.assert(interval_seconds.* > 0);
        return .matched;
    }

    return .no_match;
}

fn finishServeOptions(
    allocator: std.mem.Allocator,
    directory: []const u8,
    directory_set: bool,
    host: []const u8,
    port: u16,
    interval_seconds: u32,
) ServeOptionsResult {
    std.debug.assert(port > 0);
    std.debug.assert(interval_seconds > 0);
    if (!directory_set) {
        return .{ .ok = .{
            .directory = "",
            .directory_set = false,
            .host = host,
            .port = port,
            .interval_seconds = interval_seconds,
        } };
    }

    std.debug.assert(directory.len <= std.math.maxInt(u32));
    const expanded = path.expandHomePath(allocator, directory) catch |err| switch (err) {
        error.MissingHome => return .{ .err = .{ .missing_home = directory } },
        else => return .{ .err = .{ .path_error = directory } },
    };
    const normalized = if (expanded.ptr == directory.ptr)
        allocator.dupe(u8, expanded) catch return .{ .err = .{ .path_error = directory } }
    else
        expanded;
    std.debug.assert(normalized.len > 0);

    return .{ .ok = .{
        .directory = normalized,
        .directory_set = true,
        .host = host,
        .port = port,
        .interval_seconds = interval_seconds,
    } };
}

fn readFlagValue(args: []const []const u8, index: usize) ?[]const u8 {
    std.debug.assert(index <= args.len);
    std.debug.assert(args.len <= std.math.maxInt(u32));
    if (index >= args.len or std.mem.startsWith(u8, args[index], "-")) {
        return null;
    }
    std.debug.assert(!std.mem.startsWith(u8, args[index], "-"));
    return args[index];
}

pub fn validateDirectory(io: std.Io, directory: []const u8) bool {
    std.debug.assert(directory.len <= std.math.maxInt(u32));
    const stat = std.Io.Dir.cwd().statFile(io, directory, .{}) catch return false;
    return stat.kind == .directory;
}
