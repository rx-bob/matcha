const std = @import("std");
const assets = @import("../render/assets.zig");
const etiquette = @import("../etiquette/etiquette.zig");
const loop_options = @import("../loop/loop_options.zig");
const path = @import("../path.zig");

pub const BackendKind = loop_options.BackendKind;
pub const Status = enum { active, skipped, disabled };

pub const Persona = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8,
    backend: ?BackendKind = null,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    enabled: bool = true,
    prompt: []const u8,
    status: Status = .active,
    status_reason: ?[]const u8 = null,
    is_builtin: bool = false,
};

pub const PersonaSet = struct {
    arena: *std.heap.ArenaAllocator,
    items: []Persona,

    pub fn deinit(self: *PersonaSet, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const ParseError = error{
    InvalidFrontmatter,
    InvalidBackend,
    InvalidBoolean,
    InvalidReasoningEffort,
    InvalidPersonaId,
    UnknownPersona,
    DuplicatePersona,
    TooManyPersonas,
} || std.mem.Allocator.Error;

pub const ParsedPersona = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    backend: ?BackendKind = null,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    enabled: ?bool = null,
    prompt: []const u8,
};

pub const max_personas = 128;
pub const max_persona_bytes = 256 * 1024;

pub const builtins = [_]Persona{
    .{
        .id = "security",
        .name = "Security",
        .description = "Defensive review of authorization, validation, secrets, and trust boundaries",
        .prompt = assets.review_security.contents,
        .is_builtin = true,
    },
    .{
        .id = "etiquette",
        .name = "Etiquette",
        .description = "Repository conventions and project rule compliance",
        .prompt = assets.review_etiquette.contents,
        .is_builtin = true,
    },
    .{
        .id = "correctness",
        .name = "Correctness",
        .description = "Logic, edge cases, and lifecycle correctness",
        .prompt = assets.review_correctness.contents,
        .is_builtin = true,
    },
    .{
        .id = "architecture",
        .name = "Architecture",
        .description = "Module boundaries, dependencies, and data flow",
        .prompt = assets.review_architecture.contents,
        .is_builtin = true,
    },
};

pub const output_contract = assets.review_output_contract.contents;

pub fn parsePersonaMarkdown(bytes: []const u8) ParseError!ParsedPersona {
    if (bytes.len > max_persona_bytes) return error.InvalidFrontmatter;
    if (!std.mem.startsWith(u8, bytes, "---\n") and
        !std.mem.startsWith(u8, bytes, "---\r\n"))
    {
        return .{ .prompt = bytes };
    }
    const line_end: usize = if (std.mem.startsWith(u8, bytes, "---\r\n")) 5 else 4;
    var lines = std.mem.splitScalar(u8, bytes[line_end..], '\n');
    var result: ParsedPersona = .{ .prompt = "" };
    var body_offset = line_end;
    var closed = false;
    while (lines.next()) |raw_line| {
        const line_len = raw_line.len;
        body_offset += line_len + 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.eql(u8, line, "---")) {
            closed = true;
            break;
        }
        if (line.len == 0) continue;
        const separator = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidFrontmatter;
        const key = std.mem.trim(u8, line[0..separator], " \t");
        const value = std.mem.trim(u8, line[separator + 1 ..], " \t\r\"'");
        if (value.len == 0) return error.InvalidFrontmatter;
        if (std.mem.eql(u8, key, "name")) {
            result.name = value;
        } else if (std.mem.eql(u8, key, "description")) {
            result.description = value;
        } else if (std.mem.eql(u8, key, "backend")) {
            result.backend = std.meta.stringToEnum(BackendKind, value) orelse return error.InvalidBackend;
        } else if (std.mem.eql(u8, key, "model")) {
            result.model = value;
        } else if (std.mem.eql(u8, key, "reasoning_effort")) {
            if (!validReasoningEffort(value)) return error.InvalidReasoningEffort;
            result.reasoning_effort = value;
        } else if (std.mem.eql(u8, key, "enabled")) {
            if (std.mem.eql(u8, value, "true")) {
                result.enabled = true;
            } else if (std.mem.eql(u8, value, "false")) {
                result.enabled = false;
            } else return error.InvalidBoolean;
        }
    }
    if (!closed) return error.InvalidFrontmatter;
    result.prompt = bytes[@min(body_offset, bytes.len)..];
    return result;
}

pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    config_root: ?[]const u8,
    only: []const []const u8,
    diagnostics: ?*std.Io.Writer,
) !PersonaSet {
    std.debug.assert(repo_root.len > 0);
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    var result = PersonaSet{ .arena = arena, .items = &.{} };
    errdefer result.deinit(allocator);
    const a = arena.allocator();
    var items: std.ArrayList(Persona) = .empty;
    try items.appendSlice(a, &builtins);

    const global_root = if (config_root) |value| try path.expandHomePath(a, value) else blk: {
        const home = try path.getHome(a);
        break :blk try std.fs.path.join(a, &.{ home, ".config", "matcha", "reviewers" });
    };
    try mergeDirectory(a, io, &items, global_root);
    const project_root = try std.fs.path.join(a, &.{ repo_root, ".matcha", "reviewers" });
    try mergeDirectory(a, io, &items, project_root);

    const etiquette_block = try etiquette.loadBlock(a, io, repo_root, diagnostics);
    const etiquette_index = findIndex(items.items, "etiquette") orelse return error.InvalidPersonaId;
    if (etiquette_block) |block| {
        const entry = &items.items[etiquette_index];
        entry.prompt = try std.fmt.allocPrint(a, "{s}\n\nProject etiquette rules:\n{s}", .{ entry.prompt, block });
        entry.status = .active;
        entry.status_reason = null;
    } else if (items.items[etiquette_index].is_builtin) {
        items.items[etiquette_index].status = .skipped;
        items.items[etiquette_index].status_reason = "No etiquette/ directory found";
    }
    std.mem.sort(Persona, items.items, {}, personaLessThan);
    const filtered = try filterOnly(a, items.items, only, diagnostics);
    std.mem.sort(Persona, filtered, {}, personaLessThan);
    for (filtered) |*persona| {
        if (!persona.enabled) persona.status = .disabled;
    }
    result.items = try a.dupe(Persona, filtered);
    return result;
}

fn mergeDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    personas: *std.ArrayList(Persona),
    directory_path: []const u8,
) !void {
    var directory = std.Io.Dir.openDirAbsolute(io, directory_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer directory.close(io);
    var iterator = directory.iterate();
    var found: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        found += 1;
        if (found > max_personas) return error.TooManyPersonas;
        const id = entry.name[0 .. entry.name.len - 3];
        if (!validId(id)) return error.InvalidPersonaId;
        const file_path = try std.fs.path.join(allocator, &.{ directory_path, entry.name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(max_persona_bytes));
        const parsed = try parsePersonaMarkdown(bytes);
        const index = findIndex(personas.items, id);
        const base = if (index) |i| personas.items[i] else Persona{
            .id = id,
            .name = titleFromId(allocator, id) catch return error.OutOfMemory,
            .description = "Custom review persona",
            .prompt = "",
        };
        const merged = Persona{
            .id = try allocator.dupe(u8, id),
            .name = try allocator.dupe(u8, parsed.name orelse base.name),
            .description = try allocator.dupe(u8, parsed.description orelse base.description),
            .backend = parsed.backend orelse base.backend,
            .model = if (parsed.model) |value| try allocator.dupe(u8, value) else base.model,
            .reasoning_effort = if (parsed.reasoning_effort) |value| try allocator.dupe(u8, value) else base.reasoning_effort,
            .enabled = parsed.enabled orelse base.enabled,
            .prompt = try allocator.dupe(u8, parsed.prompt),
            .is_builtin = false,
        };
        if (index) |i| {
            personas.items[i] = merged;
        } else {
            try personas.append(allocator, merged);
        }
    }
}

fn filterOnly(
    allocator: std.mem.Allocator,
    personas: []const Persona,
    only: []const []const u8,
    diagnostics: ?*std.Io.Writer,
) ![]Persona {
    if (only.len == 0) return allocator.dupe(Persona, personas);
    var result: std.ArrayList(Persona) = .empty;
    for (only) |id| {
        const index = findIndex(personas, id) orelse {
            if (diagnostics) |writer| {
                try writer.writeAll("Unknown persona ID. Available personas:");
                for (personas) |persona| try writer.print(" {s}", .{persona.id});
                try writer.writeAll("\n");
            }
            return error.UnknownPersona;
        };
        for (result.items) |existing| {
            if (std.mem.eql(u8, existing.id, id)) return error.DuplicatePersona;
        }
        try result.append(allocator, personas[index]);
    }
    return result.toOwnedSlice(allocator);
}

fn findIndex(personas: []const Persona, id: []const u8) ?usize {
    for (personas, 0..) |persona, index| {
        if (std.mem.eql(u8, persona.id, id)) return index;
    }
    return null;
}

fn personaLessThan(_: void, left: Persona, right: Persona) bool {
    return std.mem.lessThan(u8, left.id, right.id);
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn validReasoningEffort(value: []const u8) bool {
    return std.mem.eql(u8, value, "low") or std.mem.eql(u8, value, "medium") or
        std.mem.eql(u8, value, "high") or std.mem.eql(u8, value, "xhigh") or
        std.mem.eql(u8, value, "max");
}

fn titleFromId(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    const result = try allocator.dupe(u8, id);
    for (result) |*byte| if (byte.* == '-' or byte.* == '_') {
        byte.* = ' ';
    };
    if (result.len > 0) result[0] = std.ascii.toUpper(result[0]);
    return result;
}
