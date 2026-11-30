const std = @import("std");
const subject = @import("../../src/review/review_personas.zig");

test "persona markdown parses frontmatter and body" {
    const parsed = try subject.parsePersonaMarkdown(
        "---\nname: Java Perf\ndescription: Runtime behavior\nbackend: droid\nmodel: model-x\nreasoning_effort: high\nenabled: false\n---\nReview allocations.\n",
    );
    try std.testing.expectEqualStrings("Java Perf", parsed.name.?);
    try std.testing.expectEqualStrings("Runtime behavior", parsed.description.?);
    try std.testing.expectEqual(subject.BackendKind.droid, parsed.backend.?);
    try std.testing.expectEqualStrings("model-x", parsed.model.?);
    try std.testing.expectEqualStrings("high", parsed.reasoning_effort.?);
    try std.testing.expectEqual(false, parsed.enabled.?);
    try std.testing.expectEqualStrings("Review allocations.\n", parsed.prompt);
}

test "persona markdown without frontmatter is all prompt text" {
    const parsed = try subject.parsePersonaMarkdown("Check ownership and bounds.");
    try std.testing.expectEqualStrings("Check ownership and bounds.", parsed.prompt);
    try std.testing.expect(parsed.name == null);
}

test "persona frontmatter rejects unsupported backend and malformed values" {
    try std.testing.expectError(error.InvalidBackend, subject.parsePersonaMarkdown("---\nbackend: other\n---\nx"));
    try std.testing.expectError(error.InvalidBoolean, subject.parsePersonaMarkdown("---\nenabled: yes\n---\nx"));
    try std.testing.expectError(error.InvalidReasoningEffort, subject.parsePersonaMarkdown("---\nreasoning_effort: wild\n---\nx"));
    try std.testing.expectError(error.InvalidFrontmatter, subject.parsePersonaMarkdown("---\nname: Missing end"));
}

test "security prompt requests defensive findings and rejects exploit procedures" {
    try std.testing.expect(std.mem.indexOf(u8, subject.builtins[0].prompt, "defensively") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.builtins[0].prompt, "Never generate payloads") != null);
}

test "built-in personas skip etiquette without rules and activate it with a rules file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    const repo = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo);
    const global = try std.fs.path.join(allocator, &.{ repo, "global-personas" });
    defer allocator.free(global);
    var first = try subject.resolve(allocator, io, repo, global, &.{}, null);
    defer first.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), first.items.len);
    try std.testing.expectEqual(subject.Status.skipped, find(first.items, "etiquette").status);
    try tmp.dir.createDirPath(io, "repo/etiquette");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/etiquette/rules.md", .data = "Use small bounded functions.\n" });
    var second = try subject.resolve(allocator, io, repo, global, &.{}, null);
    defer second.deinit(allocator);
    const etiquette_persona = find(second.items, "etiquette");
    try std.testing.expectEqual(subject.Status.active, etiquette_persona.status);
    try std.testing.expect(std.mem.indexOf(u8, etiquette_persona.prompt, "Use small bounded functions") != null);
}

test "project personas override global personas and register additional IDs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.matcha/reviewers");
    try tmp.dir.createDirPath(io, "global");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    const repo = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo);
    const global = try std.fs.path.join(allocator, &.{ root, "global" });
    defer allocator.free(global);
    try tmp.dir.writeFile(io, .{ .sub_path = "global/security.md", .data = "---\nname: Global Security\nbackend: droid\n---\nGlobal lens." });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.matcha/reviewers/security.md", .data = "---\nname: Project Security\nmodel: local-model\nenabled: false\n---\nProject lens." });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.matcha/reviewers/java-perf.md", .data = "---\ndescription: Allocation and GC review\n---\nInspect allocation paths." });
    var resolved = try subject.resolve(allocator, io, repo, global, &.{}, null);
    defer resolved.deinit(allocator);
    const security = find(resolved.items, "security");
    try std.testing.expectEqualStrings("Project Security", security.name);
    try std.testing.expectEqual(subject.BackendKind.droid, security.backend.?);
    try std.testing.expectEqualStrings("local-model", security.model.?);
    try std.testing.expectEqual(false, security.enabled);
    try std.testing.expectEqual(subject.Status.disabled, security.status);
    const custom = find(resolved.items, "java-perf");
    try std.testing.expectEqualStrings("Allocation and GC review", custom.description);
    try std.testing.expect(std.mem.indexOf(u8, custom.prompt, "Inspect allocation paths") != null);
}

test "only filter rejects unknown and duplicate persona IDs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const repo = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    try std.testing.expectError(error.UnknownPersona, subject.resolve(allocator, io, repo, "/no/global", &.{"unknown"}, null));
    try std.testing.expectError(error.DuplicatePersona, subject.resolve(allocator, io, repo, "/no/global", &.{ "security", "security" }, null));
}

fn find(items: []const subject.Persona, id: []const u8) subject.Persona {
    for (items) |persona| if (std.mem.eql(u8, persona.id, id)) return persona;
    unreachable;
}
