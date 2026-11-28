const std = @import("std");
pub const options = @import("loop_options.zig");

pub const Model = struct {
    id: []const u8,
    name: []const u8,
    context_window: ?u64 = null,
};

pub const ContextWindowSource = enum { explicit, catalog, family, fallback };

pub const ResolvedContextWindow = struct {
    tokens: u64,
    source: ContextWindowSource,
};

pub const default_fallback_context_window: u64 = 300_000;
pub const model_discovery_timeout_ns: u64 = 3 * std.time.ns_per_s;

pub const Catalog = struct {
    items: std.ArrayList(Model) = .empty,

    pub fn deinit(self: *Catalog, allocator: std.mem.Allocator) void {
        std.debug.assert(self.items.items.len <= self.items.capacity);
        for (self.items.items) |model| {
            allocator.free(model.id);
            allocator.free(model.name);
        }
        self.items.deinit(allocator);
        self.* = undefined;
    }

    fn append(
        self: *Catalog,
        allocator: std.mem.Allocator,
        id: []const u8,
        name: []const u8,
        context_window: ?u64,
    ) !void {
        std.debug.assert(id.len > 0);
        std.debug.assert(name.len > 0);
        std.debug.assert(self.items.items.len <= self.items.capacity);
        const owned_id = try allocator.dupe(u8, id);
        errdefer allocator.free(owned_id);
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        try self.items.append(allocator, .{
            .id = owned_id,
            .name = owned_name,
            .context_window = context_window,
        });
    }
};

pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: options.BackendKind,
    backend_bin: ?[]const u8,
) !Catalog {
    var catalog: Catalog = .{};
    errdefer catalog.deinit(allocator);
    std.debug.assert(backend_bin == null or backend_bin.?.len > 0);

    const executable = backend_bin orelse @tagName(backend);
    std.debug.assert(executable.len > 0);
    const argv: []const []const u8 = switch (backend) {
        .codex => &.{ executable, "debug", "models" },
        .droid => &.{ executable, "exec", "--help" },
        .agy => &.{ executable, "models" },
    };
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
        .timeout = .{ .duration = .{
            .raw = .fromNanoseconds(model_discovery_timeout_ns),
            .clock = .awake,
        } },
    }) catch return catalog;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return catalog;

    switch (backend) {
        .codex => try parseCodex(allocator, &catalog, result.stdout),
        .droid => try parseDroid(allocator, &catalog, result.stdout),
        .agy => try parseAgy(allocator, &catalog, result.stdout),
    }
    std.debug.assert(catalog.items.items.len <= catalog.items.capacity);
    return catalog;
}

pub fn parseCodex(allocator: std.mem.Allocator, catalog: *Catalog, bytes: []const u8) !void {
    const Parsed = struct {
        models: []const struct {
            slug: []const u8,
            display_name: []const u8,
            context_window: ?u64 = null,
            visibility: []const u8 = "list",
        },
    };
    var parsed = std.json.parseFromSlice(Parsed, allocator, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return;
    defer parsed.deinit();
    std.debug.assert(parsed.value.models.len <= bytes.len);
    std.debug.assert(catalog.items.items.len <= catalog.items.capacity);
    for (parsed.value.models) |model| {
        std.debug.assert(model.slug.len <= bytes.len);
        if (std.mem.eql(u8, model.visibility, "list")) {
            try catalog.append(allocator, model.slug, model.display_name, model.context_window);
        }
    }
}

fn parseAgy(allocator: std.mem.Allocator, catalog: *Catalog, bytes: []const u8) !void {
    std.debug.assert(catalog.items.items.len <= catalog.items.capacity);
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        std.debug.assert(tab < line.len);
        const id = std.mem.trim(u8, line[0..tab], " \t");
        const name = std.mem.trim(u8, line[tab + 1 ..], " \t");
        std.debug.assert(id.len <= tab);
        if (id.len > 0 and name.len > 0) try catalog.append(allocator, id, name, null);
    }
}

fn parseDroid(allocator: std.mem.Allocator, catalog: *Catalog, bytes: []const u8) !void {
    std.debug.assert(catalog.items.items.len <= catalog.items.capacity);
    var in_catalog = false;
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.eql(u8, trimmed, "Available Models:") or
            std.mem.eql(u8, trimmed, "Custom Models:"))
        {
            in_catalog = true;
            continue;
        }
        if (!in_catalog) continue;
        if (trimmed.len == 0) continue;
        if (std.mem.endsWith(u8, trimmed, ":")) {
            if (std.mem.eql(u8, trimmed, "Reasoning Effort:") or
                std.mem.eql(u8, trimmed, "Pinning the Latest Model:") or
                std.mem.eql(u8, trimmed, "Authentication:") or
                std.mem.eql(u8, trimmed, "Examples:") or
                std.mem.eql(u8, trimmed, "Stream JSON-RPC Mode:") or
                std.mem.eql(u8, trimmed, "Mission Mode:") or
                std.mem.eql(u8, trimmed, "Autonomy Levels:") or
                std.mem.eql(u8, trimmed, "Session Flags:") or
                std.mem.eql(u8, trimmed, "Tool Controls:")) break;
            continue;
        }
        const leading = line.len - std.mem.trimStart(u8, line, " \t").len;
        std.debug.assert(leading <= line.len);
        if (leading == 0) continue;
        const content = line[leading..];
        std.debug.assert(content.len == line.len - leading);
        var split: ?usize = null;
        var i: usize = 0;
        while (i + 1 < content.len) : (i += 1) {
            if (content[i] == ' ' and content[i + 1] == ' ') {
                split = i;
                break;
            }
        }
        const separator = split orelse continue;
        std.debug.assert(separator < content.len);
        const id = std.mem.trim(u8, content[0..separator], " ");
        const name = std.mem.trim(u8, content[separator..], " ");
        if (id.len > 0 and name.len > 0) try catalog.append(allocator, id, name, null);
    }
}

pub fn resolveContextWindow(
    explicit_override: ?u64,
    catalog: ?*const Catalog,
    model_id: ?[]const u8,
) ResolvedContextWindow {
    if (explicit_override) |tokens| {
        std.debug.assert(tokens > 0);
        return .{ .tokens = tokens, .source = .explicit };
    }
    if (catalog) |available| {
        if (model_id) |id| {
            for (available.items.items) |model| {
                if (std.mem.eql(u8, model.id, id)) {
                    if (model.context_window) |tokens| {
                        std.debug.assert(tokens > 0);
                        return .{ .tokens = tokens, .source = .catalog };
                    }
                    break;
                }
            }
        }
    }
    if (model_id) |id| {
        const family_tokens: ?u64 = if (containsIgnoreCase(id, "claude"))
            200_000
        else if (containsIgnoreCase(id, "gemini"))
            1_000_000
        else if (id.len >= 5 and std.ascii.eqlIgnoreCase(id[0..5], "gpt-6"))
            500_000
        else if (id.len >= 5 and std.ascii.eqlIgnoreCase(id[0..5], "gpt-5"))
            400_000
        else
            null;
        if (family_tokens) |tokens| return .{ .tokens = tokens, .source = .family };
    }
    return .{ .tokens = default_fallback_context_window, .source = .fallback };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    std.debug.assert(needle.len > 0);
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start <= haystack.len - needle.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}
