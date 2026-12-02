const std = @import("std");
const path = @import("../../path.zig");

pub const max_config_bytes: usize = 64 * 1024;

pub const HistoryConfig = struct {
    days: u32 = 365,
    max_commits: u32 = 2000,
};

pub const ThresholdConfig = struct {
    cyclomatic_delta: u32 = 5,
    cyclomatic_max: u32 = 15,
    nesting_min: u32 = 4,
    function_lines_max: u32 = 80,
    hotspot_touches: u32 = 10,
    co_change_min_confidence_pct: u8 = 60,
    co_change_min_commits: u32 = 3,
    fan_in_high: u32 = 10,
};

pub const ReviewConfig = struct {
    auto: bool = false,
    history: HistoryConfig = .{},
    thresholds: ThresholdConfig = .{},
};

pub const Resolved = struct {
    arena: *std.heap.ArenaAllocator,
    config: ReviewConfig,

    pub fn deinit(self: *Resolved) void {
        const parent = self.arena.child_allocator;
        self.arena.deinit();
        parent.destroy(self.arena);
    }
};

pub fn configPathAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    file_name: []const u8,
) ![]const u8 {
    std.debug.assert(file_name.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, file_name, '/') == null);
    if (environmentValue(environment, "XDG_CONFIG_HOME")) |root| {
        if (root.len > 0 and std.fs.path.isAbsolute(root)) {
            const configured = try std.fmt.allocPrint(allocator, "{s}/matcha/{s}", .{ root, file_name });
            std.debug.assert(configured.len > root.len);
            std.debug.assert(std.mem.endsWith(u8, configured, file_name));
            return configured;
        }
    }
    const config_root = try path.expandHomePath(allocator, "~/.config");
    defer allocator.free(config_root);
    const fallback = try std.fs.path.join(allocator, &.{ config_root, "matcha", file_name });
    std.debug.assert(std.mem.endsWith(u8, fallback, file_name));
    return fallback;
}

fn environmentValue(
    environment: *const std.process.Environ.Map,
    comptime key: [:0]const u8,
) ?[]const u8 {
    if (environment.get(key)) |value| return value;
    const raw = std.c.getenv(key) orelse return null;
    return std.mem.span(raw);
}

pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    user_config_path: ?[]const u8,
    project_config_path: ?[]const u8,
    diagnostic: *std.Io.Writer,
) !Resolved {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    var result: Resolved = .{ .arena = arena, .config = .{} };
    errdefer result.deinit();
    const a = arena.allocator();
    if (user_config_path) |source| {
        try applyLayer(a, io, &result.config, source, diagnostic);
    }
    if (project_config_path) |source| {
        try applyLayer(a, io, &result.config, source, diagnostic);
    }
    try validateBounds(&result.config);
    std.debug.assert(result.config.history.days > 0);
    std.debug.assert(result.config.history.max_commits > 0);
    return result;
}

fn validateBounds(config: *const ReviewConfig) !void {
    if (config.history.days == 0) return error.InvalidReviewConfig;
    if (config.history.max_commits == 0) return error.InvalidReviewConfig;
    if (config.thresholds.co_change_min_confidence_pct > 100) return error.InvalidReviewConfig;
}

fn applyLayer(
    a: std.mem.Allocator,
    io: std.Io,
    config: *ReviewConfig,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(source.len > 0);
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        source,
        a,
        .limited(max_config_bytes),
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            try diagnostic.print(
                "Cannot read review config {s}: {s}\n",
                .{ source, @errorName(err) },
            );
            return error.InvalidReviewConfig;
        },
    };
    std.debug.assert(bytes.len <= max_config_bytes);
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        bytes,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try diagnostic.print(
                "Invalid review config {s}: {s}\n",
                .{ source, @errorName(err) },
            );
            return error.InvalidReviewConfig;
        },
    };
    if (root != .object) {
        try diagnostic.print(
            "Invalid review config {s}: expected top-level object\n",
            .{source},
        );
        return error.InvalidReviewConfig;
    }
    const review = root.object.get("review") orelse return;
    if (review != .object) {
        try diagnostic.print(
            "Invalid review config {s}, field review: expected object\n",
            .{source},
        );
        return error.InvalidReviewConfig;
    }
    try applyReviewObject(config, review, source, diagnostic);
}

fn applyReviewObject(
    config: *ReviewConfig,
    review: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(review == .object);
    std.debug.assert(source.len > 0);
    var keys = review.object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        const raw = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "auto")) {
            config.auto = try readBool(raw, source, "review.auto", diagnostic);
        } else if (std.mem.eql(u8, key, "history")) {
            try applyHistory(&config.history, raw, source, diagnostic);
        } else if (std.mem.eql(u8, key, "thresholds")) {
            try applyThresholds(&config.thresholds, raw, source, diagnostic);
        } else {
            try diagnostic.print(
                "Config {s}: unknown review field {s}\n",
                .{ source, key },
            );
            return error.InvalidReviewConfig;
        }
    }
}

fn applyHistory(
    history: *HistoryConfig,
    raw: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    if (raw != .object) {
        try diagnostic.print(
            "Invalid review config {s}, field review.history: expected object\n",
            .{source},
        );
        return error.InvalidReviewConfig;
    }
    var keys = raw.object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "days")) {
            history.days = try readU32(value, source, "review.history.days", diagnostic);
            if (history.days == 0) {
                try diagnostic.print(
                    "Config {s}, field review.history.days: expected positive day count\n",
                    .{source},
                );
                return error.InvalidReviewConfig;
            }
        } else if (std.mem.eql(u8, key, "max_commits")) {
            history.max_commits = try readU32(value, source, "review.history.max_commits", diagnostic);
            if (history.max_commits == 0) {
                try diagnostic.print(
                    "Config {s}, field review.history.max_commits: expected positive commit count\n",
                    .{source},
                );
                return error.InvalidReviewConfig;
            }
        } else {
            try diagnostic.print(
                "Config {s}: unknown review history field {s}\n",
                .{ source, key },
            );
            return error.InvalidReviewConfig;
        }
    }
    std.debug.assert(history.days > 0);
    std.debug.assert(history.max_commits > 0);
}

fn applyThresholds(
    thresholds: *ThresholdConfig,
    raw: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    if (raw != .object) {
        try diagnostic.print(
            "Invalid review config {s}, field review.thresholds: expected object\n",
            .{source},
        );
        return error.InvalidReviewConfig;
    }
    var keys = raw.object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "cyclomatic_delta")) {
            thresholds.cyclomatic_delta = try readU32(value, source, "review.thresholds.cyclomatic_delta", diagnostic);
        } else if (std.mem.eql(u8, key, "cyclomatic_max")) {
            thresholds.cyclomatic_max = try readU32(value, source, "review.thresholds.cyclomatic_max", diagnostic);
        } else if (std.mem.eql(u8, key, "nesting_min")) {
            thresholds.nesting_min = try readU32(value, source, "review.thresholds.nesting_min", diagnostic);
        } else if (std.mem.eql(u8, key, "function_lines_max")) {
            thresholds.function_lines_max = try readU32(
                value,
                source,
                "review.thresholds.function_lines_max",
                diagnostic,
            );
        } else if (std.mem.eql(u8, key, "hotspot_touches")) {
            thresholds.hotspot_touches = try readU32(value, source, "review.thresholds.hotspot_touches", diagnostic);
        } else if (std.mem.eql(u8, key, "co_change_min_confidence_pct")) {
            thresholds.co_change_min_confidence_pct = try readPercentage(value, source, diagnostic);
        } else if (std.mem.eql(u8, key, "co_change_min_commits")) {
            thresholds.co_change_min_commits = try readU32(
                value,
                source,
                "review.thresholds.co_change_min_commits",
                diagnostic,
            );
        } else if (std.mem.eql(u8, key, "fan_in_high")) {
            thresholds.fan_in_high = try readU32(value, source, "review.thresholds.fan_in_high", diagnostic);
        } else {
            try diagnostic.print(
                "Config {s}: unknown review threshold field {s}\n",
                .{ source, key },
            );
            return error.InvalidReviewConfig;
        }
    }
    std.debug.assert(thresholds.co_change_min_confidence_pct <= 100);
}

fn readBool(
    raw: std.json.Value,
    source: []const u8,
    field: []const u8,
    diagnostic: *std.Io.Writer,
) !bool {
    if (raw != .bool) {
        try diagnostic.print(
            "Config {s}, field {s}: expected boolean\n",
            .{ source, field },
        );
        return error.InvalidReviewConfig;
    }
    return raw.bool;
}

fn readU32(
    raw: std.json.Value,
    source: []const u8,
    field: []const u8,
    diagnostic: *std.Io.Writer,
) !u32 {
    if (raw != .integer or raw.integer < 0 or raw.integer > std.math.maxInt(u32)) {
        try diagnostic.print(
            "Config {s}, field {s}: expected unsigned integer\n",
            .{ source, field },
        );
        return error.InvalidReviewConfig;
    }
    return @intCast(raw.integer);
}

fn readPercentage(
    raw: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !u8 {
    if (raw != .integer or raw.integer < 0 or raw.integer > 100) {
        try diagnostic.print(
            "Config {s}, field review.thresholds.co_change_min_confidence_pct: " ++
                "expected percentage from 0 to 100\n",
            .{source},
        );
        return error.InvalidReviewConfig;
    }
    return @intCast(raw.integer);
}
