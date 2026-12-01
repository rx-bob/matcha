const std = @import("std");
const nav = @import("../../src/nav/nav_index.zig");

test "queryOccurrence handles exact start, end, multi-line, nested, and fallback spans" {
    const allocator = std.testing.allocator;
    const symbols = [_]nav.Symbol{
        .{
            .name = "outer",
            .hover_md = "outer sym",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 30 },
        },
        .{
            .name = "inner",
            .hover_md = "inner sym",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 4, .end_line = 0, .end_col = 12 },
        },
        .{
            .name = "innermost",
            .hover_md = "innermost sym",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 6, .end_line = 0, .end_col = 10 },
        },
        .{
            .name = "multiline",
            .hover_md = "multiline sym",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 2, .start_col = 2, .end_line = 5, .end_col = 10 },
        },
    };
    const unsorted_occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 4, .start_col = 0, .end_line = 4, .end_col = 5 },
            .symbol_id = 1,
            .is_definition = false,
        },
        .{
            .range = .{ .start_line = 0, .start_col = 4, .end_line = 0, .end_col = 12 },
            .symbol_id = 1,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 2, .start_col = 2, .end_line = 5, .end_col = 10 },
            .symbol_id = 3,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 30 },
            .symbol_id = 0,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 0, .start_col = 6, .end_line = 0, .end_col = 10 },
            .symbol_id = 2,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 20 },
            .symbol_id = 0,
            .is_definition = false,
        },
        .{
            .range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 8 },
            .symbol_id = 2,
            .is_definition = false,
        },
        .{
            .range = .{ .start_line = 3, .start_col = 2, .end_line = 3, .end_col = 6 },
            .symbol_id = 2,
            .is_definition = false,
        },
    };
    const files = [_]nav.FileInput{
        .{ .path = "src/main.zig", .occurrences = &unsorted_occs },
    };

    var snap = try nav.Snapshot.buildAlloc(allocator, &files, &symbols);
    defer snap.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 0), snap.queryOccurrence(0, 0, 0).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 1), snap.queryOccurrence(0, 0, 4).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 2), snap.queryOccurrence(0, 0, 6).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 2), snap.queryOccurrence(0, 0, 9).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 1), snap.queryOccurrence(0, 0, 10).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 0), snap.queryOccurrence(0, 0, 12).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 0), snap.queryOccurrence(0, 0, 29).?.symbol_id);
    try std.testing.expect(snap.queryOccurrence(0, 0, 30) == null);

    try std.testing.expectEqual(@as(u32, 2), snap.queryOccurrence(0, 1, 4).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 2), snap.queryOccurrence(0, 1, 7).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 0), snap.queryOccurrence(0, 1, 8).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 0), snap.queryOccurrence(0, 1, 19).?.symbol_id);
    try std.testing.expect(snap.queryOccurrence(0, 1, 20) == null);
    try std.testing.expect(snap.queryOccurrence(0, 1, 3) == null);

    try std.testing.expect(snap.queryOccurrence(0, 2, 1) == null);
    try std.testing.expectEqual(@as(u32, 3), snap.queryOccurrence(0, 2, 2).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 2), snap.queryOccurrence(0, 3, 2).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 3), snap.queryOccurrence(0, 3, 6).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 1), snap.queryOccurrence(0, 4, 4).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 3), snap.queryOccurrence(0, 4, 7).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 3), snap.queryOccurrence(0, 5, 9).?.symbol_id);
    try std.testing.expect(snap.queryOccurrence(0, 5, 10) == null);
    try std.testing.expect(snap.queryOccurrence(0, 6, 0) == null);

    var fallback_snap = snap;
    fallback_snap.max_ends = &.{};
    fallback_snap.max_end_offsets = &.{};
    try std.testing.expectEqual(@as(u32, 2), fallback_snap.queryOccurrence(0, 0, 7).?.symbol_id);
    try std.testing.expectEqual(@as(u32, 3), fallback_snap.queryOccurrence(0, 4, 7).?.symbol_id);
    try std.testing.expect(fallback_snap.queryOccurrence(0, 5, 10) == null);
}

test "queryOccurrence prefers definition on exact duplicate span" {
    const allocator = std.testing.allocator;
    const symbols = [_]nav.Symbol{
        .{
            .name = "dup",
            .hover_md = "dup",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 2, .end_line = 0, .end_col = 6 },
        },
        .{
            .name = "other",
            .hover_md = "other",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 1, .start_col = 0, .end_line = 1, .end_col = 4 },
        },
    };
    const occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 0, .start_col = 2, .end_line = 0, .end_col = 6 },
            .symbol_id = 0,
            .is_definition = false,
        },
        .{
            .range = .{ .start_line = 0, .start_col = 2, .end_line = 0, .end_col = 6 },
            .symbol_id = 1,
            .is_definition = true,
        },
    };
    const files = [_]nav.FileInput{
        .{ .path = "a.zig", .occurrences = &occs },
    };
    var snap = try nav.Snapshot.buildAlloc(allocator, &files, &symbols);
    defer snap.deinit(allocator);

    const hit = snap.queryOccurrence(0, 0, 3).?;
    try std.testing.expect(hit.is_definition);
    try std.testing.expectEqual(@as(u32, 1), hit.symbol_id);
}

test "definition, multi-file references, and external-symbol hover convert 1-based coordinates" {
    const allocator = std.testing.allocator;
    const symbols = [_]nav.Symbol{
        .{
            .name = "Order.validate",
            .hover_md = "```java\nboolean validate(Order order)\n```\nValidates the order.",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 4, .start_col = 12, .end_line = 4, .end_col = 20 },
        },
        .{
            .name = "java.util.List",
            .hover_md = "```java\npublic interface List<E>\n```\nAn ordered collection.",
            .external = true,
            .def_file = null,
            .def_range = null,
        },
    };
    const file0_occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 4, .start_col = 12, .end_line = 4, .end_col = 20 },
            .symbol_id = 0,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 6, .start_col = 4, .end_line = 6, .end_col = 8 },
            .symbol_id = 1,
            .is_definition = false,
        },
    };
    const file1_occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 9, .start_col = 8, .end_line = 9, .end_col = 16 },
            .symbol_id = 0,
            .is_definition = false,
        },
        .{
            .range = .{ .start_line = 12, .start_col = 2, .end_line = 12, .end_col = 10 },
            .symbol_id = 0,
            .is_definition = false,
        },
    };
    const files = [_]nav.FileInput{
        .{ .path = "src/Order.java", .occurrences = &file0_occs },
        .{ .path = "src/Controller.java", .occurrences = &file1_occs },
    };

    var snap = try nav.Snapshot.buildAlloc(allocator, &files, &symbols);
    defer snap.deinit(allocator);

    const zero_def = try snap.definition(allocator, "src/Controller.java", 0, 9);
    defer zero_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), zero_def.locations.len);

    const missing_file_def = try snap.definition(allocator, "src/Missing.java", 10, 9);
    defer missing_file_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), missing_file_def.locations.len);

    const def_res = try snap.definition(allocator, "src/Controller.java", 10, 9);
    defer def_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), def_res.locations.len);
    try std.testing.expectEqualStrings("src/Order.java", def_res.locations[0].path);
    try std.testing.expectEqual(@as(u32, 5), def_res.locations[0].start_line);
    try std.testing.expectEqual(@as(u32, 13), def_res.locations[0].start_col);
    try std.testing.expectEqual(@as(u32, 5), def_res.locations[0].end_line);
    try std.testing.expectEqual(@as(u32, 21), def_res.locations[0].end_col);
    try std.testing.expect(!def_res.locations[0].external);

    const refs_res = try snap.references(allocator, "src/Order.java", 5, 13);
    defer refs_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), refs_res.locations.len);
    try std.testing.expectEqualStrings("src/Order.java", refs_res.locations[0].path);
    try std.testing.expectEqual(@as(u32, 5), refs_res.locations[0].start_line);
    try std.testing.expectEqualStrings("src/Controller.java", refs_res.locations[1].path);
    try std.testing.expectEqual(@as(u32, 10), refs_res.locations[1].start_line);
    try std.testing.expectEqualStrings("src/Controller.java", refs_res.locations[2].path);
    try std.testing.expectEqual(@as(u32, 13), refs_res.locations[2].start_line);

    const ext_def = try snap.definition(allocator, "src/Order.java", 7, 5);
    defer ext_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), ext_def.locations.len);

    const ext_hover = try snap.hover(allocator, "src/Order.java", 7, 5);
    defer ext_hover.deinit(allocator);
    try std.testing.expect(ext_hover.found);
    try std.testing.expect(ext_hover.external);
    try std.testing.expectEqualStrings("java.util.List", ext_hover.symbol_name);
    try std.testing.expectEqualStrings("```java\npublic interface List<E>\n```\nAn ordered collection.", ext_hover.markdown);
    try std.testing.expectEqual(@as(u32, 7), ext_hover.range.?.start_line);
    try std.testing.expectEqual(@as(u32, 5), ext_hover.range.?.start_col);
    try std.testing.expectEqual(@as(u32, 7), ext_hover.range.?.end_line);
    try std.testing.expectEqual(@as(u32, 9), ext_hover.range.?.end_col);

    const miss_hover = try snap.hover(allocator, "src/Order.java", 7, 9);
    defer miss_hover.deinit(allocator);
    try std.testing.expect(!miss_hover.found);
}

test "Snapshot and DualBundle JSON round-trip deterministically with zero leaks" {
    const allocator = std.testing.allocator;
    const head_symbols = [_]nav.Symbol{
        .{
            .name = "greet",
            .hover_md = "fn greet() void",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 3, .end_line = 0, .end_col = 8 },
        },
    };
    const base_symbols = [_]nav.Symbol{
        .{
            .name = "greet",
            .hover_md = "fn greet() void",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 3, .end_line = 0, .end_col = 8 },
        },
        .{
            .name = "std.debug.print",
            .hover_md = "external print",
            .external = true,
        },
    };
    const head_files = [_]nav.FileInput{
        .{
            .path = "src/shared.zig",
            .blob_id = 0,
            .occurrences = &.{
                .{
                    .range = .{ .start_line = 0, .start_col = 3, .end_line = 0, .end_col = 8 },
                    .symbol_id = 0,
                    .is_definition = true,
                },
            },
        },
    };
    const base_files = [_]nav.FileInput{
        .{
            .path = "src/shared.zig",
            .blob_id = 0,
            .occurrences = &.{
                .{
                    .range = .{ .start_line = 0, .start_col = 3, .end_line = 0, .end_col = 8 },
                    .symbol_id = 0,
                    .is_definition = true,
                },
                .{
                    .range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 9 },
                    .symbol_id = 1,
                    .is_definition = false,
                },
            },
        },
    };

    var head_snap = try nav.Snapshot.buildAlloc(allocator, &head_files, &head_symbols);
    defer head_snap.deinit(allocator);
    head_snap.truncated = true;
    head_snap.total_files = 5;

    var base_snap = try nav.Snapshot.buildAlloc(allocator, &base_files, &base_symbols);
    defer base_snap.deinit(allocator);

    const snap_json = try head_snap.writeJsonAlloc(allocator);
    defer allocator.free(snap_json);
    try std.testing.expect(std.mem.indexOf(u8, snap_json, "\"arena\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, snap_json, "\"max_ends\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, snap_json, "\"path_index\"") == null);

    var snap_writer: std.Io.Writer.Allocating = .init(allocator);
    defer snap_writer.deinit();
    try head_snap.writeJson(&snap_writer.writer);
    try std.testing.expectEqualStrings(snap_json, snap_writer.written());

    var reparsed_snap = try nav.Snapshot.parseJsonAlloc(allocator, snap_json);
    defer reparsed_snap.deinit(allocator);
    const snap_json_again = try reparsed_snap.writeJsonAlloc(allocator);
    defer allocator.free(snap_json_again);
    try std.testing.expectEqualStrings(snap_json, snap_json_again);

    const shared_blob = try allocator.dupe(u8, "fn greet() void {}\n");
    const blobs = try allocator.alloc([]const u8, 1);
    blobs[0] = shared_blob;

    var bundle: nav.DualBundle = .{
        .blobs = blobs,
        .head = head_snap,
        .base = base_snap,
        .head_status = .{
            .state = .sliced,
            .truncated = true,
            .included_files = 1,
            .total_files = 5,
        },
        .base_status = .{
            .state = .ready,
            .truncated = false,
            .included_files = 1,
            .total_files = 1,
        },
    };
    const bundle_json = try bundle.writeJsonAlloc(allocator);
    defer allocator.free(bundle_json);
    allocator.free(blobs);
    allocator.free(shared_blob);

    var parsed_bundle = try nav.DualBundle.parseJsonAlloc(allocator, bundle_json);
    defer parsed_bundle.deinit(allocator);

    const bundle_json_again = try parsed_bundle.writeJsonAlloc(allocator);
    defer allocator.free(bundle_json_again);
    try std.testing.expectEqualStrings(bundle_json, bundle_json_again);

    try std.testing.expectEqual(@as(usize, 1), parsed_bundle.blobs.len);
    try std.testing.expectEqualStrings("fn greet() void {}\n", parsed_bundle.blobFor(.head, "src/shared.zig").?);
    try std.testing.expectEqualStrings("fn greet() void {}\n", parsed_bundle.blobFor(.base, "src/shared.zig").?);
    try std.testing.expectEqual(nav.SideState.sliced, parsed_bundle.head_status.state);
    try std.testing.expect(parsed_bundle.head_status.truncated);
    try std.testing.expectEqual(@as(u32, 5), parsed_bundle.head_status.total_files);
    try std.testing.expectEqual(nav.SideState.ready, parsed_bundle.base_status.state);

    const head_def = try parsed_bundle.definition(allocator, .head, "src/shared.zig", 1, 4);
    defer head_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), head_def.locations.len);

    const base_hover = try parsed_bundle.hover(allocator, .base, "src/shared.zig", 2, 5);
    defer base_hover.deinit(allocator);
    try std.testing.expect(base_hover.found);
    try std.testing.expect(base_hover.external);
    try std.testing.expectEqualStrings("std.debug.print", base_hover.symbol_name);
}

test "DualBundle handles unavailable base side and rejects invalid payloads" {
    const allocator = std.testing.allocator;
    const partial_json =
        \\{"schema_version":1,"blobs":[],"head":null,"base":null,"head_status":{"state":"unavailable","truncated":false,"included_files":0,"total_files":0,"message":"no scip"},"base_status":{"state":"unavailable","truncated":false,"included_files":0,"total_files":0,"message":null}}
    ;
    var bundle = try nav.DualBundle.parseJsonAlloc(allocator, partial_json);
    defer bundle.deinit(allocator);

    try std.testing.expect(bundle.blobFor(.head, "a.zig") == null);
    const defs = try bundle.definition(allocator, .base, "a.zig", 1, 1);
    defer defs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), defs.locations.len);
    const hov = try bundle.hover(allocator, .head, "a.zig", 1, 1);
    defer hov.deinit(allocator);
    try std.testing.expect(!hov.found);

    try std.testing.expectError(error.DocumentTooLarge, nav.Snapshot.parseJsonAlloc(allocator, ""));
    try std.testing.expectError(error.InvalidJson, nav.Snapshot.parseJsonAlloc(allocator, "{\"schema_version\":1,\"extra\":true}"));
    try std.testing.expectError(error.InvalidNavIndex, nav.Snapshot.parseJsonAlloc(allocator, "{\"schema_version\":2}"));

    const unsorted_json =
        \\{"schema_version":1,"files":[{"path":"a.zig","blob_id":null,"occurrences":[{"range":{"start_line":2,"start_col":0,"end_line":2,"end_col":3},"symbol_id":0,"is_definition":false},{"range":{"start_line":1,"start_col":0,"end_line":1,"end_col":3},"symbol_id":0,"is_definition":true}]}],"symbols":[{"name":"x","hover_md":"","external":false,"def_file":0,"def_range":{"start_line":1,"start_col":0,"end_line":1,"end_col":3}}],"refs_offsets":[0,2],"refs":[{"file_id":0,"range":{"start_line":1,"start_col":0,"end_line":1,"end_col":3}},{"file_id":0,"range":{"start_line":2,"start_col":0,"end_line":2,"end_col":3}}],"truncated":false,"included_files":1,"total_files":1}
    ;
    try std.testing.expectError(error.InvalidNavIndex, nav.Snapshot.parseJsonAlloc(allocator, unsorted_json));

    const bad_blob_json =
        \\{"schema_version":1,"blobs":[],"head":{"schema_version":1,"files":[{"path":"a.zig","blob_id":0,"occurrences":[]}],"symbols":[],"refs_offsets":[0],"refs":[],"truncated":false,"included_files":1,"total_files":1},"base":null,"head_status":{"state":"ready","truncated":false,"included_files":1,"total_files":1,"message":null},"base_status":{"state":"unavailable","truncated":false,"included_files":0,"total_files":0,"message":null}}
    ;
    try std.testing.expectError(error.InvalidNavIndex, nav.DualBundle.parseJsonAlloc(allocator, bad_blob_json));
}

test "nav_index releases all allocations across OOM points" {
    const symbols = [_]nav.Symbol{
        .{
            .name = "foo",
            .hover_md = "fn foo() void",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 3 },
        },
    };
    const files = [_]nav.FileInput{
        .{
            .path = "a.zig",
            .occurrences = &.{
                .{
                    .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 3 },
                    .symbol_id = 0,
                    .is_definition = true,
                },
            },
        },
        .{
            .path = "b.zig",
            .occurrences = &.{
                .{
                    .range = .{ .start_line = 1, .start_col = 2, .end_line = 1, .end_col = 5 },
                    .symbol_id = 0,
                    .is_definition = false,
                },
            },
        },
    };

    var saw_build = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        if (nav.Snapshot.buildAlloc(failing.allocator(), &files, &symbols)) |built| {
            var snap = built;
            snap.deinit(failing.allocator());
            saw_build = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_build and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_build);

    var snap = try nav.Snapshot.buildAlloc(std.testing.allocator, &files, &symbols);
    defer snap.deinit(std.testing.allocator);

    const json = try snap.writeJsonAlloc(std.testing.allocator);
    defer std.testing.allocator.free(json);

    var saw_parse = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        if (nav.Snapshot.parseJsonAlloc(failing.allocator(), json)) |parsed| {
            var owned = parsed;
            owned.deinit(failing.allocator());
            saw_parse = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_parse and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_parse);

    var saw_refs = false;
    for (0..16) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        if (snap.references(failing.allocator(), "b.zig", 2, 3)) |res| {
            res.deinit(failing.allocator());
            saw_refs = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_refs and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_refs);

    var saw_hover = false;
    for (0..16) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        if (snap.hover(failing.allocator(), "b.zig", 2, 3)) |res| {
            res.deinit(failing.allocator());
            saw_hover = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_hover and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_hover);
}
