const std = @import("std");
const loop_options = @import("../loop/loop_options.zig");

pub const BackendKind = loop_options.BackendKind;
pub const Command = union(enum) { review: ReviewOptions, clean: CleanOptions, help };

pub const ReviewOptions = struct {
    target: []const u8,
    output: ?[]const u8 = null,
    only: []const []const u8 = &.{},
    backend: ?BackendKind = null,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    timeout_seconds: u64 = 300,
    timeout_explicit: bool = false,
    scip_path: ?[]const u8 = null,
    base_scip_path: ?[]const u8 = null,
    no_index: bool = false,
    serve: bool = false,
    open: bool = false,
    quiet: bool = false,
    json: bool = false,
};

pub const CleanOptions = struct { all: bool = false, repo_root: ?[]const u8 = null };
pub const ParseError = error{
    MissingTarget,
    MissingValue,
    InvalidOption,
    InvalidBackend,
    InvalidTimeout,
    InvalidReasoningEffort,
    ConflictingOutputModes,
    ConflictingIndexOptions,
    DuplicateOption,
    InvalidPersonaId,
} || std.mem.Allocator.Error;

pub const ParseResult = union(enum) { ok: Command, err: ParseError };

pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) ParseResult {
    if (args.len == 0) return .{ .err = error.MissingTarget };
    if (isHelp(args)) return .{ .ok = .help };
    if (std.mem.eql(u8, args[0], "clean")) return parseClean(args[1..]);
    var result: ReviewOptions = .{ .target = "" };
    var success = false;
    defer if (!success and result.only.len > 0) allocator.free(result.only);
    var only_seen = false;
    var output_seen = false;
    var backend_seen = false;
    var model_seen = false;
    var effort_seen = false;
    var timeout_seen = false;
    var scip_seen = false;
    var base_scip_seen = false;
    var no_index_seen = false;
    var target_seen = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .{ .ok = .help };
        if (std.mem.eql(u8, arg, "--serve")) {
            result.serve = true;
        } else if (std.mem.eql(u8, arg, "--open")) {
            result.open = true;
            result.serve = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            result.quiet = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            result.json = true;
        } else if (std.mem.eql(u8, arg, "--no-index")) {
            if (no_index_seen) return .{ .err = error.DuplicateOption };
            no_index_seen = true;
            result.no_index = true;
        } else if (hasValue(arg, "--scip")) {
            if (scip_seen) return .{ .err = error.DuplicateOption };
            scip_seen = true;
            result.scip_path = optionValue(allocator, args, &i, arg, "--scip", "--scip") catch |err| return .{ .err = err };
        } else if (hasValue(arg, "--base-scip")) {
            if (base_scip_seen) return .{ .err = error.DuplicateOption };
            base_scip_seen = true;
            result.base_scip_path = optionValue(allocator, args, &i, arg, "--base-scip", "--base-scip") catch |err| return .{ .err = err };
        } else if (hasValue(arg, "-o") or hasValue(arg, "--output")) {
            if (output_seen) return .{ .err = error.DuplicateOption };
            output_seen = true;
            const value = optionValue(allocator, args, &i, arg, "-o", "--output") catch |err| return .{ .err = err };
            result.output = value;
        } else if (hasValue(arg, "--only")) {
            if (only_seen) return .{ .err = error.DuplicateOption };
            only_seen = true;
            const value = optionValue(allocator, args, &i, arg, "--only", "--only") catch |err| return .{ .err = err };
            result.only = splitIds(allocator, value) catch |err| return .{ .err = err };
        } else if (hasValue(arg, "--backend")) {
            if (backend_seen) return .{ .err = error.DuplicateOption };
            backend_seen = true;
            const value = optionValue(allocator, args, &i, arg, "--backend", "--backend") catch |err| return .{ .err = err };
            result.backend = std.meta.stringToEnum(BackendKind, value) orelse return .{ .err = error.InvalidBackend };
        } else if (hasValue(arg, "--model")) {
            if (model_seen) return .{ .err = error.DuplicateOption };
            model_seen = true;
            result.model = optionValue(allocator, args, &i, arg, "--model", "--model") catch |err| return .{ .err = err };
        } else if (hasValue(arg, "--reasoning")) {
            if (effort_seen) return .{ .err = error.DuplicateOption };
            effort_seen = true;
            const value = optionValue(allocator, args, &i, arg, "--reasoning", "--reasoning") catch |err| return .{ .err = err };
            if (!validEffort(value)) return .{ .err = error.InvalidReasoningEffort };
            result.reasoning_effort = value;
        } else if (hasValue(arg, "--timeout")) {
            if (timeout_seen) return .{ .err = error.DuplicateOption };
            timeout_seen = true;
            const value = optionValue(allocator, args, &i, arg, "--timeout", "--timeout") catch |err| return .{ .err = err };
            result.timeout_seconds = std.fmt.parseUnsigned(u64, value, 10) catch return .{ .err = error.InvalidTimeout };
            if (result.timeout_seconds == 0 or result.timeout_seconds > 24 * 60 * 60) return .{ .err = error.InvalidTimeout };
            result.timeout_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return .{ .err = error.InvalidOption };
        } else if (!target_seen) {
            target_seen = true;
            result.target = arg;
        } else {
            return .{ .err = error.InvalidOption };
        }
    }
    if (!target_seen) return .{ .err = error.MissingTarget };
    if (result.quiet and result.json) return .{ .err = error.ConflictingOutputModes };
    if (result.no_index and (result.scip_path != null or result.base_scip_path != null)) {
        return .{ .err = error.ConflictingIndexOptions };
    }
    success = true;
    return .{ .ok = .{ .review = result } };
}

pub fn deinit(allocator: std.mem.Allocator, command: Command) void {
    switch (command) {
        .review => |options| if (options.only.len > 0) allocator.free(options.only),
        else => {},
    }
}

fn parseClean(args: []const []const u8) ParseResult {
    var result: CleanOptions = .{};
    var all_seen = false;
    var repo_seen = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--all")) {
            if (all_seen) return .{ .err = error.DuplicateOption };
            all_seen = true;
            result.all = true;
        } else if (std.mem.eql(u8, args[i], "--repo")) {
            if (repo_seen) return .{ .err = error.DuplicateOption };
            repo_seen = true;
            i += 1;
            if (i >= args.len or args[i].len == 0) return .{ .err = error.MissingValue };
            result.repo_root = args[i];
        } else {
            return .{ .err = error.InvalidOption };
        }
    }
    if (result.all and result.repo_root != null) return .{ .err = error.InvalidOption };
    return .{ .ok = .{ .clean = result } };
}

fn isHelp(args: []const []const u8) bool {
    return args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"));
}

fn hasValue(arg: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, arg, name) or (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=');
}

fn optionValue(allocator: std.mem.Allocator, args: []const []const u8, index: *usize, arg: []const u8, short_name: []const u8, long_name: []const u8) ParseError![]const u8 {
    _ = allocator;
    const name = if (std.mem.startsWith(u8, arg, short_name) and !std.mem.eql(u8, short_name, long_name)) short_name else long_name;
    if (arg.len > name.len) {
        const value = arg[name.len + 1 ..];
        if (value.len == 0) return error.MissingValue;
        return value;
    }
    index.* += 1;
    if (index.* >= args.len or args[index.*].len == 0) return error.MissingValue;
    return args[index.*];
}

fn splitIds(allocator: std.mem.Allocator, value: []const u8) ParseError![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(allocator);
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |raw_id| {
        const id = std.mem.trim(u8, raw_id, " \t");
        if (id.len == 0) return error.InvalidPersonaId;
        for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidPersonaId;
        try ids.append(allocator, id);
    }
    return ids.toOwnedSlice(allocator);
}

fn validEffort(value: []const u8) bool {
    return std.mem.eql(u8, value, "low") or std.mem.eql(u8, value, "medium") or
        std.mem.eql(u8, value, "high") or std.mem.eql(u8, value, "xhigh") or
        std.mem.eql(u8, value, "max");
}
