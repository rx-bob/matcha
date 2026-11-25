const std = @import("std");

pub const ParsedDocument = struct {
    raw: []const u8,
    title: []const u8,
    arena: std.heap.ArenaAllocator,
    data: std.json.Value,

    pub fn deinit(self: *ParsedDocument, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.free(self.title);
        allocator.free(self.raw);
    }
};

pub const DocumentParseError = error{
    CannotReadInput,
    InvalidJson,
    OutOfMemory,
};

pub fn readJsonDocument(
    io: std.Io,
    allocator: std.mem.Allocator,
    input_path: []const u8,
) DocumentParseError!ParsedDocument {
    const raw_input = std.Io.Dir.cwd().readFileAlloc(
        io,
        input_path,
        allocator,
        .limited(16 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.OutOfMemory => return DocumentParseError.OutOfMemory,
        else => return DocumentParseError.CannotReadInput,
    };
    errdefer allocator.free(raw_input);

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), raw_input, .{}) catch |err| {
        return switch (err) {
            error.OutOfMemory => DocumentParseError.OutOfMemory,
            else => DocumentParseError.InvalidJson,
        };
    };
    const title = extractTitle(parsed.value);

    return ParsedDocument{
        .raw = raw_input,
        .title = try allocator.dupe(u8, title),
        .arena = arena,
        .data = parsed.value,
    };
}

fn extractTitle(value: std.json.Value) []const u8 {
    if (value == .object) {
        if (value.object.get("title")) |title| {
            if (title == .string) {
                return title.string;
            }
        }
    }

    return "# ";
}
