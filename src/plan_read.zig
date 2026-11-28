const std = @import("std");

pub const path = @import("path.zig");

pub const PlanReadError = error{
    missing_path,
    extra_arguments,
    invalid_argument,
    missing_home,
    cannot_read_input,
    invalid_json,
    unsupported_input,
    out_of_memory,
};

pub const ParsedPlanDocument = struct {
    raw: []const u8,
    title: []const u8,
    arena: std.heap.ArenaAllocator,
    data: std.json.Value,

    pub fn deinit(self: *ParsedPlanDocument, allocator: std.mem.Allocator) void {
        std.debug.assert(self.raw.len <= std.math.maxInt(u32));
        std.debug.assert(self.title.len <= std.math.maxInt(u32));
        allocator.free(self.raw);
        allocator.free(self.title);
        self.arena.deinit();
    }
};

pub fn parsePlanReadInput(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
) PlanReadError!ParsedPlanDocument {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    const resolved = parsePlanReadArgument(allocator, args) catch |err| switch (err) {
        error.MissingHome => return PlanReadError.missing_home,
        error.OutOfMemory => return PlanReadError.out_of_memory,
        error.missing_path => return PlanReadError.missing_path,
        error.extra_arguments => return PlanReadError.extra_arguments,
        error.invalid_argument => return PlanReadError.invalid_argument,
        else => return PlanReadError.cannot_read_input,
    };
    defer if (resolved.owned_path) allocator.free(resolved.path);
    const input_path = resolved.path;

    const raw_input = std.Io.Dir.cwd().readFileAlloc(
        io,
        input_path,
        allocator,
        .limited(16 * 1024 * 1024),
    ) catch |err| {
        switch (err) {
            error.OutOfMemory => return PlanReadError.out_of_memory,
            else => return PlanReadError.cannot_read_input,
        }
    };
    defer allocator.free(raw_input);
    std.debug.assert(raw_input.len <= 16 * 1024 * 1024);

    const plan_payload = detectPlanPayload(raw_input) orelse {
        return PlanReadError.unsupported_input;
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const parsed = std.json.parseFromSlice(
        std.json.Value,
        arena.allocator(),
        plan_payload,
        .{},
    ) catch |err| {
        return switch (err) {
            error.OutOfMemory => PlanReadError.out_of_memory,
            else => PlanReadError.invalid_json,
        };
    };
    std.debug.assert(plan_payload.len <= raw_input.len);
    const raw_output = allocator.dupe(u8, plan_payload) catch return PlanReadError.out_of_memory;
    errdefer allocator.free(raw_output);
    const title = extractTitle(parsed.value);
    const title_output = allocator.dupe(u8, title) catch return PlanReadError.out_of_memory;

    return ParsedPlanDocument{
        .raw = raw_output,
        .title = title_output,
        .arena = arena,
        .data = parsed.value,
    };
}

const ResolvedPlanReadPath = struct {
    path: []const u8,
    owned_path: bool,
};

fn parsePlanReadArgument(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) (PlanReadError || path.PathError)!ResolvedPlanReadPath {
    std.debug.assert(args.len <= std.math.maxInt(u32));
    if (args.len == 0) {
        return PlanReadError.missing_path;
    }

    if (args.len > 1) {
        return PlanReadError.extra_arguments;
    }
    std.debug.assert(args.len == 1);
    std.debug.assert(args[0].len <= std.math.maxInt(u32));

    if (std.mem.startsWith(u8, args[0], "-")) {
        return PlanReadError.invalid_argument;
    }

    if (path.isHomeRelative(args[0])) {
        return ResolvedPlanReadPath{
            .path = try path.expandHomePath(allocator, args[0]),
            .owned_path = true,
        };
    }

    return ResolvedPlanReadPath{
        .path = args[0],
        .owned_path = false,
    };
}

fn detectPlanPayload(raw_input: []const u8) ?[]const u8 {
    std.debug.assert(raw_input.len <= std.math.maxInt(u32));
    const trimmed = trimLeadingWhitespace(raw_input);
    std.debug.assert(trimmed.len <= raw_input.len);
    if (trimmed.len == 0) {
        return null;
    }

    if (trimmed[0] == '{') {
        return std.mem.trim(u8, raw_input, " \t\r\n");
    }

    return extractPlanDataFromHtml(raw_input);
}

fn trimLeadingWhitespace(text: []const u8) []const u8 {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    var index: usize = 0;

    while (index < text.len) : (index += 1) {
        switch (text[index]) {
            ' ', '\t', '\r', '\n' => continue,
            else => break,
        }
    }

    std.debug.assert(index <= text.len);
    return text[index..];
}

fn extractPlanDataFromHtml(raw_input: []const u8) ?[]const u8 {
    std.debug.assert(raw_input.len <= std.math.maxInt(u32));
    const marker_double = std.mem.indexOf(u8, raw_input, "id=\"plan-data\"");
    const marker_single = if (marker_double == null)
        std.mem.indexOf(u8, raw_input, "id='plan-data'")
    else
        null;

    const marker = marker_double orelse marker_single orelse return null;
    std.debug.assert(marker_double != null or marker_single != null);

    const tag_start = std.mem.lastIndexOfAny(u8, raw_input[0..marker], "<");
    if (tag_start == null) {
        return null;
    }
    std.debug.assert(tag_start.? < marker);

    if (!std.mem.startsWith(u8, raw_input[tag_start.?..], "<script")) {
        return null;
    }

    const open_tag_end = if (tag_start) |start|
        std.mem.indexOfScalar(u8, raw_input[start..], '>')
    else
        null;
    if (open_tag_end == null) {
        return null;
    }
    std.debug.assert(tag_start.? + open_tag_end.? < raw_input.len);

    const body_start = tag_start.? + open_tag_end.? + 1;
    std.debug.assert(body_start <= raw_input.len);
    const close_tag = std.mem.indexOf(u8, raw_input[body_start..], "</script>");
    if (close_tag == null) {
        return null;
    }
    std.debug.assert(close_tag.? <= raw_input.len - body_start);

    return std.mem.trim(u8, raw_input[body_start..][0..close_tag.?], " \t\r\n");
}

fn extractTitle(value: std.json.Value) []const u8 {
    if (value == .object) {
        if (value.object.get("title")) |title| {
            if (title == .string) {
                std.debug.assert(title.string.len <= std.math.maxInt(u32));
                return title.string;
            }
        }
    }

    return "# ";
}
