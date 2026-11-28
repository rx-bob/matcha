const std = @import("std");
const subject = @import("../../src/serve/serve_options.zig");
const ParseError = subject.ParseError;
const ServeOptionsResult = subject.ServeOptionsResult;
const default_host = subject.default_host;
const default_interval_seconds = subject.default_interval_seconds;
const default_port = subject.default_port;
const errors = subject.errors;
const parseInterval = subject.parseInterval;
const parsePort = subject.parsePort;
const parseServeOptions = subject.parseServeOptions;
const path = subject.path;
const validateDirectory = subject.validateDirectory;

test "parseServeOptions accepts directory with defaults" {
    const allocator = std.testing.allocator;
    const result = parseServeOptions(allocator, &.{"~/matcha"});
    const options = switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
    defer allocator.free(options.directory);

    const home = try path.expandHomePath(allocator, "~");
    defer allocator.free(home);
    const expected = try std.fmt.allocPrint(allocator, "{s}/matcha", .{home});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, options.directory);
    try std.testing.expect(options.directory_set);
    try std.testing.expectEqualStrings(default_host, options.host);
    try std.testing.expectEqual(default_port, options.port);
    try std.testing.expectEqual(default_interval_seconds, options.interval_seconds);
}

test "parseServeOptions accepts explicit directory without home marker" {
    const allocator = std.testing.allocator;
    const result = parseServeOptions(allocator, &.{"/tmp/matcha"});
    const options = switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
    defer allocator.free(options.directory);
    try std.testing.expectEqualStrings("/tmp/matcha", options.directory);
    try std.testing.expect(options.directory_set);
}

test "parseServeOptions parses separated flag overrides" {
    const allocator = std.testing.allocator;
    const result = parseServeOptions(allocator, &.{
        "/tmp/matcha",
        "--host",
        "127.0.0.1",
        "--port",
        "8123",
        "--interval",
        "10",
    });
    const options = switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
    defer allocator.free(options.directory);
    try std.testing.expectEqualStrings("/tmp/matcha", options.directory);
    try std.testing.expectEqualStrings("127.0.0.1", options.host);
    try std.testing.expectEqual(@as(u16, 8123), options.port);
    try std.testing.expectEqual(@as(u32, 10), options.interval_seconds);
}

test "parseServeOptions parses equals-style flag overrides" {
    const allocator = std.testing.allocator;
    const result = parseServeOptions(allocator, &.{
        "--host=127.0.0.1",
        "--port=8123",
        "--interval=10",
        "/tmp/matcha",
    });
    const options = switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
    defer allocator.free(options.directory);
    try std.testing.expectEqualStrings("/tmp/matcha", options.directory);
    try std.testing.expectEqualStrings("127.0.0.1", options.host);
    try std.testing.expectEqual(@as(u16, 8123), options.port);
    try std.testing.expectEqual(@as(u32, 10), options.interval_seconds);
}

test "parseServeOptions rejects missing flag values" {
    const allocator = std.testing.allocator;
    try expectError(.missing_value, "--host", parseServeOptions(allocator, &.{"--host"}));
    try expectError(.missing_value, "--port", parseServeOptions(allocator, &.{"--port"}));
    try expectError(.missing_value, "--interval", parseServeOptions(allocator, &.{"--interval"}));
    try expectError(
        .missing_value,
        "--host",
        parseServeOptions(allocator, &.{ "/tmp/matcha", "--host", "--port", "80" }),
    );
}

test "parseServeOptions rejects unknown flags" {
    const allocator = std.testing.allocator;
    try expectError(
        .unknown_option,
        "--theme",
        parseServeOptions(allocator, &.{ "--theme", "dracula" }),
    );
    try expectError(.unknown_option, "-x", parseServeOptions(allocator, &.{"-x"}));
}

test "parseServeOptions rejects extra positional arguments" {
    const allocator = std.testing.allocator;
    try expectError(
        .extra_arguments,
        "/tmp/other",
        parseServeOptions(allocator, &.{ "/tmp/matcha", "/tmp/other" }),
    );
}

test "parseServeOptions leaves directory unset when missing" {
    const allocator = std.testing.allocator;
    const result = parseServeOptions(allocator, &.{});
    const options = switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
    defer allocator.free(options.directory);
    try std.testing.expectEqualStrings("", options.directory);
    try std.testing.expect(!options.directory_set);
    try std.testing.expectEqualStrings(default_host, options.host);
    try std.testing.expectEqual(default_port, options.port);
    try std.testing.expectEqual(default_interval_seconds, options.interval_seconds);
}

test "parseServeOptions rejects invalid ports" {
    const allocator = std.testing.allocator;
    try expectError(
        .invalid_port,
        "0",
        parseServeOptions(allocator, &.{ "--port", "0", "/tmp/matcha" }),
    );
    try expectError(
        .invalid_port,
        "abc",
        parseServeOptions(allocator, &.{ "--port", "abc", "/tmp/matcha" }),
    );
    try expectError(
        .invalid_port,
        "65536",
        parseServeOptions(allocator, &.{ "--port=65536", "/tmp/matcha" }),
    );
    try expectError(
        .invalid_port,
        "",
        parseServeOptions(allocator, &.{ "--port=", "/tmp/matcha" }),
    );
    try expectError(
        .missing_value,
        "--port",
        parseServeOptions(allocator, &.{ "--port", "-1", "/tmp/matcha" }),
    );
}

test "parseServeOptions rejects invalid intervals" {
    const allocator = std.testing.allocator;
    try expectError(
        .invalid_interval,
        "0",
        parseServeOptions(allocator, &.{ "--interval", "0", "/tmp/matcha" }),
    );
    try expectError(
        .invalid_interval,
        "abc",
        parseServeOptions(allocator, &.{ "--interval", "abc", "/tmp/matcha" }),
    );
    try expectError(
        .invalid_interval,
        "",
        parseServeOptions(allocator, &.{ "--interval=", "/tmp/matcha" }),
    );
    try expectError(
        .missing_value,
        "--interval",
        parseServeOptions(allocator, &.{ "--interval", "-5", "/tmp/matcha" }),
    );
}

test "parseServeOptions expands home marker in directory" {
    const allocator = std.testing.allocator;
    const result = parseServeOptions(allocator, &.{"~/plans"});
    const options = switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
    defer allocator.free(options.directory);
    const home = try path.expandHomePath(allocator, "~");
    defer allocator.free(home);
    const expected = try std.fmt.allocPrint(allocator, "{s}/plans", .{home});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, options.directory);
}

test "parsePort accepts valid ports" {
    try std.testing.expectEqual(@as(u16, 1), try parsePort("1"));
    try std.testing.expectEqual(@as(u16, 27004), try parsePort("27004"));
    try std.testing.expectEqual(@as(u16, 65535), try parsePort("65535"));
}

test "parsePort rejects invalid ports" {
    try std.testing.expectError(ParseError.InvalidPort, parsePort(""));
    try std.testing.expectError(ParseError.InvalidPort, parsePort("0"));
    try std.testing.expectError(ParseError.InvalidPort, parsePort("abc"));
    try std.testing.expectError(ParseError.InvalidPort, parsePort("12a"));
    try std.testing.expectError(ParseError.InvalidPort, parsePort("-1"));
}

test "parseInterval accepts valid intervals" {
    try std.testing.expectEqual(@as(u32, 1), try parseInterval("1"));
    try std.testing.expectEqual(@as(u32, 5), try parseInterval("5"));
    try std.testing.expectEqual(@as(u32, 3600), try parseInterval("3600"));
}

test "parseInterval rejects invalid intervals" {
    try std.testing.expectError(ParseError.InvalidInterval, parseInterval(""));
    try std.testing.expectError(ParseError.InvalidInterval, parseInterval("0"));
    try std.testing.expectError(ParseError.InvalidInterval, parseInterval("abc"));
    try std.testing.expectError(ParseError.InvalidInterval, parseInterval("12a"));
    try std.testing.expectError(ParseError.InvalidInterval, parseInterval("-5"));
}

test "validateDirectory accepts real directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(directory);
    try std.testing.expect(validateDirectory(std.testing.io, directory));
}

test "validateDirectory rejects missing path" {
    try std.testing.expect(!validateDirectory(std.testing.io, "/tmp/matcha-nonexistent-12345"));
}

test "validateDirectory rejects file path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/file.txt",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(file_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file.txt", .data = "data" });
    try std.testing.expect(!validateDirectory(std.testing.io, file_path));
}

pub fn expectError(
    expected_tag: std.meta.Tag(errors.CliError),
    expected_value: []const u8,
    result: ServeOptionsResult,
) !void {
    switch (result) {
        .ok => return error.ExpectedError,
        .err => |cli_error| {
            try std.testing.expectEqual(expected_tag, std.meta.activeTag(cli_error));
            const actual = switch (cli_error) {
                .missing_value => |v| v,
                .unknown_option => |v| v,
                .extra_arguments => |v| v,
                .invalid_port => |v| v,
                .invalid_interval => |v| v,
                else => return error.WrongError,
            };
            try std.testing.expectEqualStrings(expected_value, actual);
        },
    }
}
